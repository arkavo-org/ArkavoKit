import ArkavoCatalog
import Foundation
import Synchronization
import XCTest
@testable import ArkavoPublishing

/// What holds an update from its prepare to its save, however often it is merged and signed again: the account it was
/// begun for, the say before each signature, and who it may be sealed for.
@MainActor
final class UpdateRulesTests: CatalogTagServiceTestCase {
    private let officialFQN = CatalogAudience.officialAttribute(subject: CatalogFixtures.sub)!

    /// What `work` throws.
    private func failure<Value>(_ message: String = "expected a failure", file: StaticString = #filePath, line: UInt = #line,
                                of work: () async throws -> Value) async -> (any Error)? {
        do {
            _ = try await work()
            XCTFail(message, file: file, line: line)
            return nil
        } catch {
            return error
        }
    }

    // MARK: - The account

    /// Another account signs in while the archive is hashed. Its passkey would sign, and it has no part in this.
    func testAPublishIsForTheAccountItBeganWith() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        let session = h.session
        h.wire.before { request in
            if request.url?.path == "/node" {
                session.value = TestTokens.token(sub: TestTokens.owner, exp: PublisherHarness.expiry)
            }
        }

        let outcome = await h.publish()

        XCTAssertEqual(outcome.beforeCommit, .notSignedIn, "\(outcome)")
        try await assertUntouched(h)
    }

    /// The same during each read of the three ways to list an uploaded archive.
    func testAnUploadIsListedForTheAccountItIsOfAlone() async throws {
        let other = TestTokens.token(sub: TestTokens.owner, exp: PublisherHarness.expiry)
        let publication = CatalogFixtures.publication(policyID, hash: PublisherHarness.hash)
        let unlisted = UnlistedPublication(publication, account: sub)
        let ways: [(String, (PublisherHarness) async throws -> PublishedEntry)] = [
            ("the kept value", { try await $0.publisher.list(unlisted) }),
            ("the publication", { try await $0.publisher.list(publication) }),
            ("the archive again", { try await $0.uploadAgain(publication, prepared: nil) }),
        ]
        for (way, list) in ways {
            // Each read of the session after the first one, in turn.
            for read in 2...3 {
                let h = PublisherHarness(for: self)
                await h.stub.setBlobSizes([PublisherHarness.size])
                try h.manifests.store(CatalogFixtures.recordingManifest, for: PublisherHarness.hash)
                let (session, reads) = (h.session, PublisherHarness.Slot(0))
                h.sessionRead.value = {
                    reads.change { $0 += 1 }
                    if reads.value == read { session.value = other }
                }
                let refused = await failure(way) { try await list(h) }
                XCTAssertEqual(refused as? IrohPublishError ?? (refused as? CatalogCommitFailure)?.error, .notSignedIn,
                               "\(way), read \(read)")
                try await assertUntouched(h, "\(way), read \(read)")
            }
        }

        // During the question for the archive.
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        try h.manifests.store(CatalogFixtures.recordingManifest, for: PublisherHarness.hash)
        let session = h.session
        h.wire.before { request in
            if request.url?.path.hasPrefix("/blobs/") == true { session.value = other }
        }
        let refused = await failure { try await h.publisher.list(unlisted) }
        XCTAssertEqual((refused as? CatalogCommitFailure)?.error, .notSignedIn)
        XCTAssertEqual((refused as? CatalogCommitFailure)?.unlisted.account, sub)
        try await assertUntouched(h, "during the question for the archive")
    }

    /// No prompt, push or update, for either account, and nothing recorded.
    private func assertUntouched(_ h: PublisherHarness, _ context: String = "", file: StaticString = #filePath,
                                 line: UInt = #line) async throws {
        XCTAssertEqual(h.passkey.prompts.count, 0, "\(context): prompted", file: file, line: line)
        let pushes = await h.pushes()
        XCTAssertEqual(pushes, 0, "\(context): pushed", file: file, line: line)
        let puts = await h.stub.requests.filter { $0.method == "PUT" }.count
        XCTAssertEqual(puts, 0, "\(context): saved", file: file, line: line)
        for account in [sub, TestTokens.owner] {
            XCTAssertEqual(h.published.contentIDs(sub: account), [], context, file: file, line: line)
        }
    }

    func testAnUpdateForAnotherAccountIsRefusedBeforeAnyRequest() async throws {
        let h = harness()
        for change in [CatalogChange.list(publication("rec-a")), .remove(contentID: "rec-a"), .setProfile(nil, basedOn: .absent)] {
            await expect(.notAuthenticated) {
                _ = try await h.service.prepare(change, for: TestTokens.owner, requiredStoredAudience: nil,
                                                requiredNewAudience: nil, beforeSigning: { _ in })
            }
        }
        await expect(.notAuthenticated) { try await h.service.remove(contentID: "rec-a", for: TestTokens.owner) }
        await expect(.notAuthenticated) { _ = try await h.service.removeAll(for: TestTokens.owner) }
        await expect(.notAuthenticated) { _ = try await h.service.hasCatalog(for: TestTokens.owner) }
        // A token that names nobody can't be shown to be the account's.
        h.credentials.token = "not-a-cwt"
        await expect(.notAuthenticated) { try await upsert(h, publication("rec-a")) }
        await expect(.notAuthenticated) { _ = try await h.service.readLiveCatalog() }
        await expect(.notAuthenticated) { _ = try await h.service.hasCatalog() }
        await expect(.notAuthenticated) { _ = try await h.service.removeAll() }
        let requests = await h.stub.requests.count
        XCTAssertEqual(requests, 0)
    }

    /// A retry is for the account that uploaded the archive, whoever is signed in.
    func testARetryForAnotherAccountIsRefusedBeforeAnyRequest() async throws {
        let h = PublisherHarness(for: self)
        let publication = CatalogFixtures.publication("rec-a")
        for token in [PublisherHarness.validToken, nil] {
            h.session.value = token
            let account = token == nil ? sub : TestTokens.owner
            let listed = await failure { try await h.publisher.list(publication, for: account) } as? CatalogCommitFailure
            XCTAssertEqual(listed?.error, .notSignedIn)
            XCTAssertEqual(listed?.unlisted, UnlistedPublication(publication, account: account), "for the account it is of")
            let pushed = await failure { try await h.uploadAgain(publication, for: account, prepared: nil) }
            XCTAssertEqual(pushed as? IrohPublishError, .notSignedIn)
        }
        assertEqual(await h.lines(), [])
        try await assertUntouched(h)
    }

    /// The kept update is of the first account, and the second one is signed in and named.
    func testAKeptUpdateOfAnotherAccountPushesNothing() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        await h.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        let outcome = await h.publish()
        let failed = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        let (requests, pushes) = (await h.lines().count, await h.pushes())
        h.session.value = TestTokens.token(sub: TestTokens.owner, exp: PublisherHarness.expiry)

        let refused = await failure {
            try await h.uploadAgain(failed.publication, for: TestTokens.owner, prepared: try XCTUnwrap(failed.prepared))
        }

        XCTAssertEqual(refused as? IrohPublishError, .notSignedIn)
        assertEqual(await h.lines(after: requests), [])
        assertEqual(await h.pushes(), pushes)
        XCTAssertEqual(h.approval.calls.count, 2, "the publish's own")
    }

    // MARK: - The say before each signature

    /// The archive is listed when the publish prepares, so nothing needs a signature or an upload. Another device then
    /// takes it down, and the commit would list it again.
    func testWhatIsListedAgainAtTheCommitIsAskedAboutFirst() async throws {
        for approves in [false, true] {
            let h = PublisherHarness(for: self)
            await h.stub.setBlobSizes([PublisherHarness.size])
            let listed = try await CatalogFixtures.entry(policyID, hash: PublisherHarness.hash)
            await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([listed]))
            let without = try await CatalogFixtures.envelope([])
            let stub = h.stub
            h.wire.before { request in
                if request.url?.path.hasPrefix("/blobs/") == true { await stub.setPointer(seq: 4, envelope: without) }
            }
            h.approval.onCall { _ in if !approves { throw PublisherHarness.AppError(code: 7) } }

            let outcome = await h.publish()

            XCTAssertEqual(h.approval.calls.map(\.manifestJSON), [CatalogFixtures.recordingManifest], "approves \(approves)")
            XCTAssertEqual(h.passkey.prompts.count, approves ? 1 : 0)
            assertEqual(try await h.listed(), approves ? [policyID] : [])
            if approves {
                XCTAssertNotNil(outcome.entry, "\(outcome)")
            } else {
                let refused = try XCTUnwrap(outcome.atCommit, "\(outcome)")
                XCTAssertEqual(refused.error, .notApproved)
                XCTAssertEqual(refused.refusal as? PublisherHarness.AppError, PublisherHarness.AppError(code: 7))
                XCTAssertFalse(h.isPublished(policyID))
                // What the error carries finishes it, once the app approves.
                h.approval.onCall(nil)
                try await h.publisher.list(refused.unlisted)
                assertEqual(try await h.listed(), [policyID])
                assertEqual(await h.pushes(), 0)
            }
        }
    }

    /// Another device saves while the prompt is up or during the upload: one more signature, and one more question, with
    /// the session of then. A refusal carries the update for a retry, which asks again.
    func testASecondSignatureIsAskedAboutAndARefusalKeepsTheUpdate() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        await h.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        let failed = await h.publish()
        let kept = try XCTUnwrap(failed.atCommit?.prepared, "\(failed)")
        XCTAssertEqual(h.approval.calls.count, 2, "the prompt and the upload")

        await h.stub.setPointer(seq: 9, envelope: try await CatalogFixtures.envelope(listing: ["rec-x"]))
        let renewed = TestTokens.token(sub: sub, exp: PublisherHarness.expiry + 60)
        h.session.value = renewed
        h.approval.onCall { _ in throw PublisherHarness.AppError(code: 7) }
        for attempt in 1...2 {
            let refused = await failure { try await h.publisher.commit(kept) } as? CatalogCommitFailure
            XCTAssertEqual(refused?.error, .notApproved, "\(attempt)")
            XCTAssertEqual(refused?.refusal as? PublisherHarness.AppError, PublisherHarness.AppError(code: 7), "\(attempt)")
            XCTAssertTrue(refused?.prepared === kept)
            XCTAssertEqual(refused?.unlisted, failed.atCommit?.unlisted)
            XCTAssertEqual(h.approval.calls.last?.authToken, renewed)
            XCTAssertFalse(kept.isSpent)
        }
        XCTAssertEqual(h.passkey.prompts.count, 1, "no second prompt")
        assertEqual(try await h.listed(), ["rec-x"])

        h.approval.onCall(nil)
        try await h.publisher.commit(kept)
        XCTAssertEqual(h.approval.calls.count, 5)
        XCTAssertEqual(h.passkey.prompts.count, 2)
        assertEqual(try await h.listed(), ["rec-x", policyID])
    }

    /// Before the upload the app gets what it threw, and nothing is on the node. After it, every way to list the archive
    /// that asks for a signature says what is left to do.
    func testARefusalSaysWhatIsLeftToFinishOnceTheArchiveIsOnTheNode() async throws {
        let refusal = PublisherHarness.AppError(code: 7)
        let early = PublisherHarness(for: self)
        for call in 1...2 {
            early.approval.onCall { _ in if early.approval.calls.count.isMultiple(of: 2) == (call == 2) { throw refusal } }
            let outcome = await early.publish()
            XCTAssertEqual(outcome.other as? PublisherHarness.AppError, refusal, "\(call): \(outcome)")
            assertEqual(await early.pushes(), 0, "\(call)")
        }

        // The node refuses the passkey, so the update is spent, and the retry has to sign.
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        await h.stub.failV2Puts(status: 403, error: "passkey credential unknown", times: 1)
        let outcome = await h.publish()
        let failed = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        XCTAssertNil(failed.prepared)
        XCTAssertNil(failed.refusal, "the node's refusal, not the app's")
        h.approval.onCall { _ in throw refusal }
        let ways: [(String, () async throws -> PublishedEntry)] = [
            ("the publication", { try await h.publisher.list(failed.publication) }),
            ("the kept value", { try await h.publisher.list(failed.unlisted) }),
        ]
        for (name, list) in ways {
            let refused = await failure(name) { try await list() } as? CatalogCommitFailure
            XCTAssertEqual(refused?.error, .notApproved, name)
            XCTAssertEqual(refused?.refusal as? PublisherHarness.AppError, refusal, name)
            XCTAssertNil(refused?.prepared, name)
            XCTAssertEqual(refused?.unlisted, failed.unlisted, name)
        }
        XCTAssertEqual(h.passkey.prompts.count, 1)
        h.approval.onCall(nil)
        try await h.publisher.list(failed.unlisted)
        assertEqual(try await h.listed(), [policyID])
        assertEqual(await h.pushes(), 1)
    }

    /// Whatever makes a commit sign again: the say comes before each prompt.
    func testEverySignatureOfAnUpdateIsAskedAbout() async throws {
        typealias Step = (name: String, make: (Harness) async throws -> Void)
        let steps: [Step] = [
            ("the catalog moved before the save", { h in try await self.seed(h, seq: 9, listing: ["rec-x"]) }),
            ("the node has another base", { h in
                await h.stub.moveBaseBeforeNextV2Put(seq: 9, envelope: try await CatalogFixtures.envelope(listing: ["rec-x"]))
            }),
            ("the node refused the passkey", { h in
                await h.stub.failV2Puts(status: 403, error: "passkey credential unknown", times: 1)
            }),
        ]
        for step in steps {
            let h = harness()
            let asked = PublisherHarness.Slot<[Int]>([])
            let prompts = { @MainActor in h.fake.prompts.count }
            let prepared = try await h.service.prepare(
                .list(publication("rec-a")), for: sub, requiredStoredAudience: nil, requiredNewAudience: nil,
                beforeSigning: { token in
                    XCTAssertEqual(token, h.credentials.token)
                    let count = await prompts()
                    asked.change { $0.append(count) }
                })
            try await step.make(h)
            do {
                try await commit(h, prepared)
            } catch CatalogTagError.passkeyRefused {
                try await commit(h, prepared)
            }
            XCTAssertEqual(h.fake.prompts.count, 2, step.name)
            XCTAssertEqual(asked.value, [0, 1], "\(step.name): once before each prompt")
            let listed = try await h.stub.currentCatalog()?.entry(contentID: "rec-a")
            XCTAssertNotNil(listed, step.name)
        }
    }

    // MARK: - Who it may be sealed for

    /// The stored catalog is for the campaign, and its profile was written for those viewers. The creator has everyone on
    /// Arkavo chosen: a listing would show it to all of them.
    func testAListingIsHeldToWhoItMayBeSealedFor() async throws {
        let manifest = CatalogFixtures.recordingManifest(attributes: [officialFQN])
        for allowed in [[.campaign], [.creator, .purchase, .campaign], [], [.everyone], nil] as [Set<CatalogAudience.Kind>?] {
            let context = "\(String(describing: allowed))"
            let h = PublisherHarness(for: self, archiveManifest: .success(manifest), everyone: { _ in true })
            await h.stub.setBlobSizes([PublisherHarness.size])
            var stored = ArkavoCatalog.CreatorCatalog(owner: sub)
            try stored.setProfile(AccountProfile(description: "For members."))
            await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope(document: stored.encoded()))

            let outcome = await h.publish(requiredStoredAudience: [.campaign], requiredNewAudience: allowed)

            guard allowed?.contains(.everyone) ?? true else {
                XCTAssertEqual(outcome.beforeCommit, .newAudienceMismatch(.everyone), "\(context): \(outcome)")
                XCTAssertTrue(h.sealer.seals.isEmpty, "\(context): sealed")
                XCTAssertEqual(h.approval.calls.count, 0, context)
                try await assertUntouched(h, context)
                continue
            }
            XCTAssertNotNil(outcome.entry, "\(context): \(outcome)")
            assertEqual(try await h.catalog.storedAudience().kind, .everyone, context)
        }
    }

    /// The two requirements are asked again where the commit merges again, before it seals anything.
    func testTheAudienceOfNowIsHeldToItAtTheCommitToo() async throws {
        for allowed in [[.campaign], nil] as [Set<CatalogAudience.Kind>?] {
            let h = harness()
            // The recording is for either.
            let either = publication("rec-a", manifest: CatalogFixtures.recordingManifest(
                attributes: [CatalogFixtures.campaignFQN, CatalogFixtures.creatorFQN]))
            let prepared = try await h.service.prepare(.list(either), for: sub, requiredStoredAudience: nil, requiredNewAudience: allowed,
                                                       beforeSigning: { _ in })
            XCTAssertEqual(prepared.audience, .campaign(id: CatalogFixtures.campaignID))
            XCTAssertEqual(prepared.requiredNewAudience, allowed)
            // The campaign is gone: the account's own attribute is the audience of now.
            h.credentials.campaign = nil
            let seals = h.sealer.seals.count
            guard allowed == nil else {
                for attempt in 1...2 {
                    await expect(.newAudienceMismatch(.creator), "\(attempt)") { try await commit(h, prepared) }
                }
                XCTAssertEqual(h.sealer.seals.count, seals, "nothing sealed again")
                XCTAssertEqual(h.fake.prompts.count, 1)
                XCTAssertFalse(prepared.isSpent)
                assertEqual(await v2Puts(h).count, 0)
                XCTAssertEqual(prepared.audience, .campaign(id: CatalogFixtures.campaignID), "as it was")
                continue
            }
            try await commit(h, prepared)
            XCTAssertEqual(prepared.audience?.kind, .creator)
            assertEqual(try await h.service.storedAudience().kind, .creator)
        }
    }

    /// Renames, removals and profiles are held to it like listings, and nothing that seals nothing is.
    func testEachChangeSaysWhoItIsSealedFor() async throws {
        let changes: [CatalogChange] = [
            .list(publication("rec-b")), .remove(contentID: "rec-a"), .removeAll,
            .rename(contentID: "rec-a", title: try XCTUnwrap(RecordingTitle("New"))),
            .setProfile(AccountProfile(description: "Films."), basedOn: .absent),
        ]
        for change in changes {
            for allowed in [[.campaign], [.everyone]] as [Set<CatalogAudience.Kind>] {
                let h = harness()
                try await seed(h, seq: 3, listing: ["rec-a"])
                let prepare = { try await h.service.prepare(change, for: self.sub, requiredStoredAudience: nil, requiredNewAudience: allowed,
                                                            beforeSigning: { _ in }) }
                if allowed == [.everyone] {
                    await expect(.newAudienceMismatch(.campaign)) { _ = try await prepare() }
                    XCTAssertTrue(h.sealer.seals.isEmpty)
                    await assertNothingSigned(h)
                } else {
                    let prepared = try await prepare()
                    XCTAssertEqual(prepared.audience?.kind, .campaign)
                }
            }
        }
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        let unchanged = try await h.service.prepare(.list(publication("rec-a")), for: sub, requiredStoredAudience: nil,
                                                    requiredNewAudience: [], beforeSigning: { _ in })
        XCTAssertNil(unchanged.audience, "it seals nothing")
        XCTAssertTrue(unchanged.isAlreadyListed)
    }

    func testTheNewErrorsHaveTheirOwnMapping() {
        for kind in CatalogAudience.Kind.allCases {
            XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.newAudienceMismatch(kind)), .newAudienceMismatch(kind))
            XCTAssertEqual("\(CatalogTagError.newAudienceMismatch(kind))", "newAudienceMismatch(\(kind))")
        }
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.profileChanged), .profileChanged)
    }

    /// An app that words every error in one place passes the publisher's own through it as well.
    func testThePublishersOwnErrorKeepsItsMeaning() {
        for own in [IrohPublishError.signingCancelled, .outcomeUnknown, .newerArchiveUploaded, .suspended] {
            XCTAssertEqual(IrohPublishError(catalogError: own), own)
        }
        XCTAssertEqual(IrohPublishError(catalogError: URLError(.timedOut)), .serviceUnreachable)
    }

    // MARK: - What an update lists

    /// The publisher records what the update lists, so it takes the publication from it, and pushes no other archive for it.
    func testAKeptUpdateIsForItsOwnPublicationAlone() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        let kept = try await h.catalog.prepare(.list(publication("rec-a")), beforeSigning: { _ in })
        let before = await h.lines().count
        let others = [publication("rec-b"), publication("rec-a", hash: PublisherHarness.hash), publication("rec-a", title: "Other")]
        for other in others {
            let refused = await failure { try await h.uploadAgain(other, prepared: kept) }
            XCTAssertEqual(refused as? IrohPublishError, .notAccepted)
        }
        assertEqual(await h.lines(after: before), [])
        assertEqual(await h.pushes(), 0)

        let entry = try await h.publisher.commit(kept)
        XCTAssertEqual(entry.publication, publication("rec-a"))
        XCTAssertEqual(h.published.contentIDs(sub: sub), ["rec-a"])

        // One that lists nothing is the catalog service's.
        let saved = await h.lines().count
        for change in [CatalogChange.remove(contentID: "rec-a"), .setProfile(AccountProfile(description: "Films."), basedOn: .absent)] {
            let update = try await h.catalog.prepare(change, beforeSigning: { _ in })
            let refused = await failure { try await h.publisher.commit(update) }
            XCTAssertEqual(refused as? IrohPublishError, .notAccepted)
        }
        let puts = await h.stub.requests.dropFirst(saved).filter { $0.method == "PUT" }.count
        XCTAssertEqual(puts, 0)
    }

    /// A size no archive has is refused like any other wrong one.
    func testASizeOutOfRangeIsRefused() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        let huge = CatalogFixtures.publication(policyID, hash: PublisherHarness.hash, size: .max)
        let again = await failure { try await h.uploadAgain(huge, prepared: nil) }
        XCTAssertEqual(again as? IrohPublishError, .notAccepted)
        let listed = await failure { try await h.publisher.list(UnlistedPublication(huge, account: self.sub)) }
        XCTAssertEqual(listed as? IrohPublishError, .payloadNotIngested)
        try await assertUntouched(h)
    }

    // MARK: - The manifests

    /// A source's answer counts for the recordings it was asked about, and for no other.
    func testASourceAnswersForWhatItWasAskedAlone() async throws {
        let away = String(repeating: "99", count: 32)
        let manifests = CatalogFixtures.manifestStore(for: self)
        let source = ExtraManifests(kept: manifests, answers: [
            away: CatalogFixtures.recordingManifest,
            CatalogFixtures.hashB: CatalogFixtures.recordingManifest(attributes: [officialFQN]),
            CatalogFixtures.hashA: CatalogFixtures.recordingManifest(attributes: [officialFQN]),
        ])
        let stub = CatalogStub(sub: sub)
        await stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-x", hash: away),
        ]))
        let token = Self.validToken
        let service = CatalogTagService.test(stub: stub, storage: MemoryStorage(), tokenProvider: { token }, manifests: source,
                                             now: { Self.now })
        try await service.upsert(publication("rec-a"))
        XCTAssertEqual(manifests.manifest(payloadHash: away), CatalogFixtures.recordingManifest, "kept once it was verified")
        XCTAssertEqual(manifests.manifest(payloadHash: CatalogFixtures.hashA), CatalogFixtures.recordingManifest,
                       "the publication's own")
        XCTAssertNil(manifests.manifest(payloadHash: CatalogFixtures.hashB))
    }

    /// Only the archive with the payload's bytes gives its manifest.
    func testAnArchiveGivesTheManifestOfItsOwnBytesAlone() throws {
        let archive = URL(fileURLWithPath: "/archive.tdf")
        func read(_ hash: String) throws -> RecordingManifest? {
            try RecordingManifest.read(archive: archive, payloadHash: CatalogFixtures.hashA, hash: { _ in hash },
                                       manifest: { _ in CatalogFixtures.recordingManifest })
        }
        XCTAssertEqual(try read(CatalogFixtures.hashA),
                       RecordingManifest(json: CatalogFixtures.recordingManifest, proof: .hashedArchive))
        XCTAssertNil(try read(CatalogFixtures.hashB))
    }

    // MARK: - The queue

    /// A cancelled update that waits for another one's prompt ends at once, and the ones after it still wait their turn.
    func testACancelledUpdateWaitsForNoOther() async throws {
        let h = harness()
        let (open, opened) = AsyncStream<Void>.makeStream()
        let (closed, close) = AsyncStream<Void>.makeStream()
        h.fake.whileOpen = {
            guard h.fake.prompts.count == 1 else { return }
            opened.finish()
            for await _ in closed {}
        }
        let service = h.service
        let (a, b, c) = (publication("rec-a"), publication("rec-b"), publication("rec-c"))
        let first = Task { try await service.upsert(a) }
        for await _ in open {}
        let before = await h.stub.requests.count
        let second = Task { try await service.upsert(b) }
        await Task.yield()
        second.cancel()
        do {
            _ = try await ending { try await second.value }
            XCTFail("listed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        // Behind the cancelled one, which is over, and behind the first, whose prompt is still open. A fifth of a second is
        // long for a request that would go out now.
        let third = Task { try await service.upsert(c) }
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(10))
            assertEqual(await h.stub.requests.count, before, "an update began before the first one was over")
        }
        XCTAssertEqual(h.fake.prompts.count, 1)
        assertEqual(await v2Puts(h).count, 0)
        close.finish()
        _ = try await first.value
        _ = try await third.value
        assertEqual(try await h.stub.currentCatalog()?.entries.map(\.contentID), ["rec-a", "rec-c"])
        assertEqual(await v2Puts(h).map { $0.headers["If-Match"] ?? $0.headers["If-None-Match"] }, ["*", "\"1\""])
    }
}

/// A source that says more than it is asked.
private struct ExtraManifests: CatalogManifestStore {
    let kept: CatalogManifestDirectory
    let answers: [String: Data]

    func manifest(for payloadHash: String, size _: UInt64) async throws -> RecordingManifest? { nil }
    func keptManifest(for payloadHash: String, size: UInt64) async -> RecordingManifest? {
        kept.keptManifest(for: payloadHash, size: size)
    }
    func store(_ manifest: RecordingManifest, for payloadHash: String) async throws {
        try kept.store(manifest, for: payloadHash)
    }
    func manifests(for _: [CatalogManifestRequest]) async throws -> [String: RecordingManifest] {
        answers.mapValues { RecordingManifest(json: $0, proof: .hashedArchive) }
    }
}

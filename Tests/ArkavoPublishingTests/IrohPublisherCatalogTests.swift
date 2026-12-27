import ArkavoCatalog
import OpenTDFKit
import XCTest
@testable import ArkavoPublishing

/// `IrohPublisher` over the catalog cycle: what happens around the passkey prompt, which failures come before the commit
/// and which at it, what a retry needs, whose recording a refusal names, and the records that follow the catalog.
@MainActor
final class IrohPublisherCatalogTests: XCTestCase {
    private typealias Slot = PublisherHarness.Slot

    private let sub = TestTokens.sub
    private let policyID = CatalogFixtures.policyID
    private let archiveHash = PublisherHarness.hash
    /// The file-name id of the recording file every publish here names.
    private let fileKey = CatalogContentID.fileKey(forRecordingFileName: PublisherHarness.fileName)
    private var ownerRead: String { "GET /publish/recordings/\(archiveHash)" }
    private var ingestPoll: String { "GET /blobs/\(archiveHash)" }
    private var catalogRead: String { "GET /v2/catalogs/\(sub)" }
    private var catalogPut: String { "PUT /v2/catalogs/\(sub)" }

    /// A harness whose node confirms an ingest at the first ask.
    private func harness(_ arrange: (CatalogStub) async -> Void = { _ in }) async -> PublisherHarness {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        await arrange(h.stub)
        return h
    }

    private func published(_ h: PublisherHarness, _ reason: String = "", file: StaticString = #filePath,
                           line: UInt = #line) async throws -> PublishedEntry {
        let outcome = await h.publish()
        return try XCTUnwrap(outcome.entry, "\(reason) \(outcome)", file: file, line: line)
    }

    /// The failure at the commit a publish ends in.
    private func commitFailure(_ h: PublisherHarness, _ reason: String = "", file: StaticString = #filePath,
                               line: UInt = #line) async throws -> CatalogCommitFailure {
        let outcome = await h.publish()
        return try XCTUnwrap(outcome.atCommit, "\(reason) \(outcome)", file: file, line: line)
    }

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

    /// Stores a catalog of `entries` at `seq`, as another device would.
    private func store(_ entries: [ArkavoCatalog.CreatorCatalog.Entry], seq: UInt64 = 3, on h: PublisherHarness) async throws {
        await h.stub.setPointer(seq: seq, envelope: try await CatalogFixtures.envelope(entries))
    }

    // MARK: - Publish around the prompt

    func testPublishSignsAfterTheChecksAndBeforeTheUploadThenSavesAfterIngest() async throws {
        let h = await harness()
        let (stub, node, starts, hashes) = (h.stub, h.node, h.nodeStarts, h.archiveHashes)
        var linesWhileOpen: [String] = []
        var stepsWhileOpen: [Int] = []
        h.passkey.whileOpen = {
            linesWhileOpen = await stub.requests.map(\.line)
            stepsWhileOpen = [starts.value, hashes.value, await node.pushes.count]
        }

        let publication = try await published(h).publication

        // The prompt comes after every step that can fail without a signature, and before the upload.
        XCTAssertEqual(linesWhileOpen, ["GET /node", catalogRead])
        XCTAssertEqual(stepsWhileOpen, [1, 1, 0], "the node was asked for, the archive was hashed, nothing was pushed")
        // Ingest is confirmed before the catalog is saved.
        assertEqual(await h.lines(), [
            "GET /node",
            catalogRead,
            // Whose the node says the archive is: asked after the prompt, before the session.
            ownerRead,
            "POST /publish/sessions",
            ingestPoll,
            // The node recorded this account as the owner: its last write of the ingest.
            ownerRead,
            // After the signature, right before the PUT: still no pointer.
            catalogRead,
            catalogPut,
        ])
        XCTAssertEqual(h.passkey.prompts.count, 1)

        XCTAssertEqual(publication.payloadHash, archiveHash)
        XCTAssertEqual(publication.payloadSize, UInt64(PublisherHarness.size))
        XCTAssertEqual(publication.publishedAt, PublisherHarness.now)
        XCTAssertEqual(publication.contentID, policyID)
        let put = try unwrapped(await h.puts().last)
        assertEqual(try await put.sentCatalog().entries.map(\.payloadHash), [archiveHash])
        XCTAssertTrue(h.isPublished(publication.contentID))
    }

    func testPublishUploadsNoMetadataBlob() async throws {
        let h = await harness()
        _ = try await published(h)

        let pushes = await h.node.pushes
        XCTAssertEqual(pushes.map(\.file), [PublisherHarness.archive], "the recording is the only iroh push")
        assertEqual(await h.lines().filter { !$0.hasPrefix("GET ") }, ["POST /publish/sessions", catalogPut],
                    "no request of its own for metadata")
        // The metadata travels inside the envelope, in its entry.
        let put = try unwrapped(await h.puts().last)
        let entry = try unwrapped(try await put.sentCatalog().entries.first)
        XCTAssertEqual(entry.metadata, h.sealer.metadataSeals.first?.ztdf)
        XCTAssertEqual(try put.putBody().indexKeys, [["contentID", "payloadHash", "payloadSize", "version"]])
    }

    func testMetadataTitleFallsBackToTheRecordingDisplayTitle() async throws {
        let fallback = "October 19, 2026 at 1:02 AM"
        let cases: [(String, String, String)] = [
            ("the recording's title", "Studio session", "Studio session"),
            ("an empty title", "", fallback),
            ("a blank title", "  \n ", fallback),
            ("a long title, cut at a character", String(repeating: "é", count: 300), String(repeating: "é", count: 256)),
        ]
        for (reason, title, expected) in cases {
            let h = await harness()
            let outcome = await h.publish(title: title, fallbackTitle: fallback)
            XCTAssertEqual(outcome.entry?.publication.title, expected, "\(reason): \(outcome)")
            let entry = try unwrapped(try await h.stub.currentCatalog()?.entries.first, reason)
            let metadata = try await CatalogFixtures.metadata(of: entry)
            XCTAssertEqual(metadata.title, expected, reason)
            XCTAssertLessThanOrEqual(metadata.title.utf8.count, 512, reason)
        }
    }

    func testMetadataTitleIsTheUntitledOneWhenBothTitlesAreEmpty() async throws {
        let untitled = TestServices.untitled
        XCTAssertEqual(IrohPublisher.catalogTitle("", fallback: "", untitled: untitled), untitled)
        XCTAssertEqual(IrohPublisher.catalogTitle(" \n", fallback: "\t ", untitled: untitled), untitled)
        XCTAssertEqual(IrohPublisher.catalogTitle("", fallback: " Display ", untitled: untitled), "Display")

        let h = await harness()
        let outcome = await h.publish(title: "  ", fallbackTitle: "\n")
        XCTAssertEqual(outcome.entry?.publication.title, untitled, "\(outcome)")
        let entry = try unwrapped(try await h.stub.currentCatalog()?.entries.first)
        assertEqual(try await CatalogFixtures.metadata(of: entry).title, untitled)
    }

    func testNoPromptWhenAStepBeforeTheSignatureFails() async {
        let small = #"{"endpointId":"\#(CatalogStub.nodeEndpoint)","relayUrl":null,"directAddresses":[],"maxBlobBytes":5}"#
        let cases: [(String, IrohPublishError, PublisherHarness, (CatalogStub) async -> Void)] = [
            ("node 503", .serviceUnreachable, PublisherHarness(for: self),
             { await $0.setNode(503, #"{"error":"down"}"#) }),
            ("over maxBlobBytes", .tooLarge(5), PublisherHarness(for: self), { await $0.setNode(200, small) }),
            ("unreadable archive", .notAccepted,
             PublisherHarness(for: self, archiveHash: .failure(CocoaError(.fileReadNoPermission))), { _ in }),
            ("not a hash", .notAccepted, PublisherHarness(for: self, archiveHash: .success("xyz")), { _ in }),
        ]
        for (reason, expected, h, arrange) in cases {
            await arrange(h.stub)
            let outcome = await h.publish()
            XCTAssertEqual(outcome.beforeCommit, expected, "\(reason): \(outcome)")
            XCTAssertTrue(h.passkey.prompts.isEmpty, "\(reason): no prompt")
            assertEqual(await h.lines(), ["GET /node"], "\(reason): no catalog read, session or upload")
        }

        // What the app throws in place of its node comes out as it is.
        let failure = PublisherHarness.AppError(code: 4)
        let h = PublisherHarness(for: self, nodeFailure: failure)
        let outcome = await h.publish()
        XCTAssertEqual(outcome.other as? PublisherHarness.AppError, failure, "\(outcome)")
        XCTAssertTrue(h.passkey.prompts.isEmpty, "no prompt")
        assertEqual(await h.lines(), ["GET /node"])
    }

    func testAnArchiveWhoseManifestCantBeReadIsRefusedBeforeThePrompt() async {
        let h = PublisherHarness(for: self, archiveManifest: .failure(CocoaError(.fileReadCorruptFile)))
        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, .catalogChecksFailed, "\(outcome)")
        XCTAssertTrue(h.passkey.prompts.isEmpty, "no prompt")
        assertEqual(await h.lines(), ["GET /node"], "no catalog read, session or upload")
        XCTAssertEqual(h.archiveHashes.value, 1, "read after the hash")
        assertEqual(await h.pushes(), 0)
    }

    func testACancelledSignatureUploadsNothing() async {
        let h = await harness()
        h.passkey.behavior = .cancel
        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, .signingCancelled, "\(outcome)")
        assertEqual(await h.pushes(), 0)
        assertEqual(await h.lines(), ["GET /node", catalogRead], "no session, and the node is never asked whose it is")
        XCTAssertEqual(h.deviceToken.calls, [], "no device token")
        XCTAssertFalse(h.isPublished(policyID))
    }

    func testDeviceTokenIsAskedForAfterThePrompt() async throws {
        let h = await harness()
        let (stub, device) = (h.stub, h.deviceToken)
        let linesAtFirstAsk = Slot<[String]?>(nil)
        // Hold the assertion open long enough for any earlier ask to show itself.
        var askedWhileOpen: Int?
        h.passkey.whileOpen = {
            try? await Task.sleep(for: .milliseconds(150))
            askedWhileOpen = device.calls.count
        }
        device.onCall { _ in
            if linesAtFirstAsk.value == nil { linesAtFirstAsk.value = await stub.requests.map(\.line) }
        }

        _ = try await published(h)

        XCTAssertEqual(askedWhileOpen, 0, "no ask while the passkey prompt is open")
        XCTAssertEqual(linesAtFirstAsk.value, ["GET /node", catalogRead],
                       "after the prompt's reads, before the ownership read and POST /publish/sessions")
        let requests = await h.stub.requests
        let session = try XCTUnwrap(requests.first { $0.line == "POST /publish/sessions" })
        XCTAssertEqual(session.headers["X-Entity-Token"], "device-token-1")
        let token = PublisherHarness.validToken
        XCTAssertEqual(h.deviceToken.calls, [token, token, token],
                       "the ownership read and the session, then the owner wait, then the catalog update")
        assertEqual(await h.puts().map { $0.headers["X-Entity-Token"] }, ["device-token-1"])
    }

    // MARK: - Approval

    func testAPublishCancelledWhileItIsApprovedIsACancellation() async {
        let h = await harness()
        h.approval.onCall { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let outcome = await Task { await h.publish() }.value
        XCTAssertTrue(outcome.other is CancellationError, "\(outcome)")
        XCTAssertEqual(h.passkey.prompts.count, 0)
        assertEqual(await h.pushes(), 0)
    }

    func testEveryUploadIsApprovedAndNothingElseIs() async throws {
        let refusal = PublisherHarness.AppError(code: 1)
        let h = await harness()
        await h.stub.setOwners(["none"], payloadHash: archiveHash)
        // Uploaded, but the node asks for the archive again.
        let first = try await commitFailure(h)
        XCTAssertEqual(first.error, .recordingHasNoOwner)
        XCTAssertEqual(h.approval.calls.count, 2)

        // Uploading it again needs no prompt, and is asked about all the same.
        h.approval.onCall { _ in throw refusal }
        let refused = await failure("uploaded without approval") {
            try await h.uploadAgain(first.publication, prepared: first.prepared)
        }
        XCTAssertEqual(refused as? PublisherHarness.AppError, refusal)
        assertEqual(await h.pushes(), 1)
        h.approval.onCall(nil)
        await h.stub.setOwners(["none", "you"], payloadHash: archiveHash)
        _ = try await h.uploadAgain(first.publication, prepared: first.prepared)
        assertEqual(await h.pushes(), 2)
        XCTAssertEqual(h.approval.calls.count, 4)

        // What uploads no recording asks nothing: publishing the listed archive again, and a removal.
        h.approval.onCall { _ in throw refusal }
        _ = try await published(h)
        try await h.publisher.remove(contentID: policyID)
        assertEqual(await h.pushes(), 2)
        XCTAssertEqual(h.approval.calls.count, 4)
        assertEqual(try await h.listed(), [])
    }

    func testAListedArchiveTheNodeLostIsApprovedBeforeItIsUploadedAgain() async throws {
        let refusal = PublisherHarness.AppError(code: 2)
        for approves in [true, false] {
            // The node no longer has the blob until it is pushed.
            let h = await harness { await $0.setBlobSizes([nil, PublisherHarness.size]) }
            if !approves { h.approval.onCall { _ in throw refusal } }
            try await store([try await CatalogFixtures.entry(policyID, hash: archiveHash)], on: h)
            let outcome = await h.publish()
            if approves {
                XCTAssertEqual(outcome.entry?.contentID, policyID, "\(outcome)")
            } else {
                XCTAssertEqual(outcome.other as? PublisherHarness.AppError, refusal, "\(outcome)")
            }
            assertEqual(await h.pushes(), approves ? 1 : 0)
            XCTAssertEqual(h.approval.calls.count, 1, "once: no signature was needed")
        }
    }

    // MARK: - The audience

    func testNoAudienceIsRefusedBeforeAnyRequest() async throws {
        let h = await harness()
        try await h.publisher.list(CatalogFixtures.publication("rec-a"))
        let before = await h.lines().count
        let prompts = h.passkey.prompts.count
        // A campaign that is not a number gives the catalog no audience.
        h.campaign.value = "campaign-1"
        let phases = Slot<[PublishPhase]>([])

        let outcome = await h.publish(phase: { step in phases.change { $0.append(step) } })

        XCTAssertEqual(outcome.beforeCommit, .noAudience, "\(outcome)")
        assertEqual(await h.lines(after: before), [], "not even GET /node")
        XCTAssertEqual(h.passkey.prompts.count, prompts, "no passkey sheet")
        XCTAssertEqual(phases.value, [.checking])
        XCTAssertEqual(h.nodeStarts.value, 0)
        XCTAssertEqual(h.archiveHashes.value, 0)
        assertEqual(await h.pushes(), 0)
        XCTAssertTrue(h.isPublished("rec-a"), "the record is kept")
    }

    func testAChoiceOfEveryoneWithoutAPermitStopsEveryUploadBeforeAnything() async throws {
        let refusals: [(EveryoneAudienceRefusal, IrohPublishError)] = [
            (.unanswered, .everyoneUnchecked), (.notPermitted, .everyoneNotPermitted),
        ]
        for (refusal, expected) in refusals {
            let h = PublisherHarness(for: self, everyone: { _ in throw refusal })
            let phases = Slot<[PublishPhase]>([])
            let outcome = await h.publish(phase: { step in phases.change { $0.append(step) } })
            XCTAssertEqual(outcome.beforeCommit, expected, "\(outcome)")
            XCTAssertEqual(phases.value, [.checking], "\(refusal)")

            // The retry that pushes the archive again, without a kept update, and the one that only lists.
            let publication = CatalogFixtures.publication("rec-a")
            let pushing = await failure("\(refusal): nothing may be pushed") {
                try await h.uploadAgain(publication, prepared: nil)
            }
            XCTAssertEqual(pushing as? IrohPublishError, expected)
            let listing = await failure("\(refusal): nothing may be listed") { try await h.publisher.list(publication) }
            XCTAssertEqual((listing as? CatalogCommitFailure)?.error, expected)

            assertEqual(await h.lines(), [], "\(refusal): not even GET /node")
            XCTAssertEqual(h.passkey.prompts.count, 0, "\(refusal): no passkey sheet")
            XCTAssertEqual(h.nodeStarts.value, 0, "\(refusal)")
            XCTAssertEqual(h.sealer.envelopeSeals.count, 0, "\(refusal)")
            assertEqual(await h.pushes(), 0, "\(refusal)")
        }
    }

    func testAKeptUpdateIsNotPushedAgainWithoutAPermit() async throws {
        let refusal = Slot<EveryoneAudienceRefusal?>(nil)
        let h = PublisherHarness(for: self, everyone: { _ in
            if let refusal = refusal.value { throw refusal }
            return false
        })
        await h.stub.setBlobSizes([PublisherHarness.size])
        await h.stub.failV2Puts(status: 422, error: "payload \(archiveHash) manifest is not stored", times: 1)
        let first = try await commitFailure(h)
        XCTAssertEqual(first.error, .manifestNotStored)

        // The creator chose everyone on Arkavo since, and the platform gives no answer now.
        refusal.value = .unanswered
        let refused = await failure("nothing may be pushed") {
            try await h.uploadAgain(first.publication, prepared: first.prepared)
        }
        XCTAssertEqual(refused as? IrohPublishError, .everyoneUnchecked)
        assertEqual(await h.pushes(), 1, "the first publish's alone")
        assertEqual(await h.puts().count, 1)
        XCTAssertEqual(h.passkey.prompts.count, 1)
    }

    func testARemovalAndAClearNeedNoAudience() async throws {
        let h = PublisherHarness(for: self)
        try await h.publisher.list(CatalogFixtures.publication("rec-a"))
        try await h.publisher.list(CatalogFixtures.publication("rec-b", hash: CatalogFixtures.hashB))
        // A listing has no audience now. Taking content down keeps the attribute the catalog's envelope has.
        h.campaign.value = "campaign-1"
        try await h.publisher.remove(contentID: "rec-a")
        XCTAssertFalse(h.isPublished("rec-a"))
        assertEqual(try await h.listed(), ["rec-b"])
        assertEqual(try await h.publisher.clearCatalog(of: sub), true)
        assertEqual(try await h.listed(), [])
        for seal in h.sealer.envelopeSeals {
            XCTAssertEqual(try CatalogFixtures.attributes(of: seal.ztdf), [CatalogFixtures.campaignFQN])
        }
    }

    func testAnAccountWithoutPatreonPublishesRemovesAndEmptiesItsCatalog() async throws {
        let h = PublisherHarness(for: self, archiveManifest: .success(CatalogFixtures.creatorManifest))
        h.campaign.value = nil
        await h.stub.setBlobSizes([PublisherHarness.size])

        let contentID = try await published(h).contentID
        assertEqual(await h.pushes(), 1, "the archive is uploaded")
        XCTAssertTrue(h.isPublished(contentID))
        assertEqual(try await h.listed(), [contentID])

        // A removal, with no campaign.
        try await h.publisher.remove(contentID: contentID)
        XCTAssertFalse(h.isPublished(contentID))
        assertEqual(try await h.listed(), [])

        // Published again, then emptied, with no campaign.
        _ = try await published(h)
        assertEqual(try await h.publisher.clearCatalog(of: sub), true)
        assertEqual(try await h.listed(), [])
        XCTAssertFalse(h.isPublished(contentID))
        XCTAssertEqual(h.sealer.envelopeSeals.count, 4)
        for seal in h.sealer.envelopeSeals {
            XCTAssertEqual(try CatalogFixtures.attributes(of: seal.ztdf), [CatalogFixtures.creatorFQN],
                           "sealed for the creator's own account, and nothing of Patreon's")
        }
    }

    func testAnAccountWithoutPatreonStillNeedsThePublishingEntitlement() async throws {
        let h = PublisherHarness(for: self, token: TestTokens.token(sub: sub, exp: PublisherHarness.expiry, entitlements: []),
                                 archiveManifest: .success(CatalogFixtures.creatorManifest))
        h.campaign.value = nil
        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, .entitlementRequired, "\(outcome)")
        assertEqual(await h.lines(), [])
        XCTAssertTrue(h.passkey.prompts.isEmpty)
    }

    // MARK: - What a retry needs

    func testFailureAfterUploadKeepsThePublicationForRetry() async throws {
        // A failed PUT after the upload: the retry commits the kept update and pushes nothing again.
        let h = await harness { await $0.failV2Puts(status: 503, error: "storage unavailable", times: 1) }
        let failed = try await commitFailure(h)
        XCTAssertEqual(failed.publication.recordingManifest, CatalogFixtures.recordingManifest,
                       "the publication carries what a relist needs without the archive")
        try await h.publisher.commit(try XCTUnwrap(failed.prepared))
        assertEqual(await h.pushes(), 1, "the recording was pushed once")
        XCTAssertTrue(h.isPublished(policyID))

        // A signature cancelled in the commit's re-run, after the upload: the retry lists afresh, and pushes nothing.
        let cancelled = await harness()
        await cancelled.stub.moveBaseBeforeNextV2Put(
            seq: 4, envelope: try await CatalogFixtures.envelope(listing: ["rec-x"]))
        let passkey = cancelled.passkey
        passkey.whileOpen = { if passkey.prompts.count == 2 { passkey.behavior = .cancel } }
        let lapsed = try await commitFailure(cancelled)
        XCTAssertEqual(lapsed.error, .signingCancelled)
        XCTAssertFalse(cancelled.isPublished(policyID))
        passkey.whileOpen = nil
        passkey.behavior = .sign
        try await cancelled.publisher.list(lapsed.publication)
        assertEqual(await cancelled.pushes(), 1, "a retry never pushes the recording again")
        XCTAssertTrue(cancelled.isPublished(policyID))
        assertEqual(try await cancelled.listed(), [policyID, "rec-x"])
    }

    func testACommitFailureKeepsWhatItsRetryNeeds() async throws {
        // A node failure: the retry commits the kept bundle, with no prompt.
        let h = await harness { await $0.failV2Puts(status: 503, error: "storage unavailable", times: 1) }
        let failed = try await commitFailure(h)
        XCTAssertEqual(failed.error, .serviceUnreachable)
        XCTAssertEqual(failed.publication.payloadHash, archiveHash)
        XCTAssertEqual(failed.publication.contentID, policyID)
        XCTAssertFalse(h.isPublished(policyID))
        try await h.publisher.commit(try XCTUnwrap(failed.prepared))
        XCTAssertEqual(h.passkey.prompts.count, 1, "the kept bundle needs no second prompt")
        XCTAssertTrue(h.isPublished(policyID))

        // The sign-in expired during the upload: after a sign-in the kept bundle goes with the fresh token.
        let expired = await harness()
        let session = expired.session
        expired.passkey.whileOpen = { session.value = TestTokens.token(sub: TestTokens.sub, exp: 1_792_371_723) }
        let lapsed = try await commitFailure(expired)
        XCTAssertEqual(lapsed.error, .signInExpired)
        assertEqual(await expired.puts().count, 0)
        session.value = TestTokens.token(sub: TestTokens.sub, exp: PublisherHarness.expiry + 3600)
        try await expired.publisher.commit(try XCTUnwrap(lapsed.prepared))
        XCTAssertEqual(expired.passkey.prompts.count, 1)
        XCTAssertTrue(expired.isPublished(policyID))

        // The node refused the passkey: nothing kept can be sent, so the retry lists afresh and signs again.
        let refused = await harness { await $0.failV2Puts(status: 403, error: "passkey credential revoked", times: 1) }
        let refusal = try await commitFailure(refused)
        XCTAssertEqual(refusal.error, .passkeyNotAccepted)
        XCTAssertNil(refusal.prepared, "a spent update is not kept")
        try await refused.publisher.list(refusal.publication)
        XCTAssertEqual(refused.passkey.prompts.count, 2)
        XCTAssertTrue(refused.isPublished(policyID))
    }

    func testSignedOutAtTheCommitKeepsTheUpdateForTheNextSignIn() async throws {
        let h = await harness()
        // The token goes once the node was asked for the ingest.
        let session = h.session
        h.wire.after { request in
            if request.url?.path.hasPrefix("/blobs/") == true { session.value = nil }
        }

        let failed = try await commitFailure(h)
        XCTAssertEqual(failed.error, .notSignedIn)
        let kept = try XCTUnwrap(failed.prepared, "nothing was sent, so the update is kept")
        assertEqual(await h.puts().count, 0)

        // Signed in again: the kept bundle goes with no second prompt.
        session.value = PublisherHarness.validToken
        try await h.publisher.commit(kept)
        XCTAssertEqual(h.passkey.prompts.count, 1)
        XCTAssertTrue(h.isPublished(failed.publication.contentID))
    }

    func testAFailedRelistKeepsItsSignatureForTheNextRetry() async throws {
        let h = await harness { await $0.failV2Puts(status: 503, error: "storage unavailable", times: 1) }
        let publication = CatalogFixtures.publication("rec-a")

        let failed = await failure { try await h.publisher.list(publication) }
        let relisted = try XCTUnwrap(failed as? CatalogCommitFailure)
        XCTAssertEqual(relisted.error, .serviceUnreachable)
        let kept = try XCTUnwrap(relisted.prepared, "the relist's signed update is kept")
        XCTAssertEqual(h.passkey.prompts.count, 1)
        XCTAssertFalse(h.isPublished("rec-a"))

        // The next retry commits it: no second prompt.
        try await h.publisher.commit(kept)
        XCTAssertEqual(h.passkey.prompts.count, 1)
        XCTAssertTrue(h.isPublished("rec-a"))
    }

    func testARetryAfterALostAnswerStillMovesTheRecordsOfTheReplacedEntry() async throws {
        let h = await harness()
        // The catalog lists the recording's earlier archive under its file-name id, which this device recorded.
        try await store([
            try await CatalogFixtures.entry(fileKey, hash: CatalogFixtures.hashA),
            try await CatalogFixtures.entry("rec-other", hash: CatalogFixtures.hashC),
        ], on: h)
        h.published.record(sub: sub, contentID: fileKey, payloadHash: CatalogFixtures.hashA, fileKey: fileKey)

        // The node saves the update, and its answer never arrives.
        await h.stub.loseNextV2PutResponse()
        let lost = try await commitFailure(h)
        XCTAssertEqual(lost.error, .outcomeUnknown)
        assertEqual(try await h.listed(), ["rec-other", policyID], "the node holds the update")
        XCTAssertEqual(h.published.contentIDs(sub: sub), [fileKey], "nothing recorded yet")

        // The retry finds the entry listed and the earlier one gone. It still reports the replace, and the earlier
        // record and link are forgotten.
        let entry = try await h.publisher.commit(try XCTUnwrap(lost.prepared))

        XCTAssertEqual(entry.contentID, policyID)
        XCTAssertEqual(entry.replaced, [fileKey])
        XCTAssertEqual(h.published.contentIDs(sub: sub), [policyID])
        XCTAssertEqual(h.published.links(sub: sub), [policyID: fileKey])
        assertEqual(await h.puts().count, 1, "the retry saved nothing more")
        XCTAssertEqual(h.passkey.prompts.count, 1, "and signed nothing")
    }

    func testARetryReportsAndRecordsTheEntryItsReRunResolved() async throws {
        for relists in [false, true] {
            let h = await harness { await $0.failV2Puts(status: 503, error: "storage unavailable", times: 1) }
            let failed = try await commitFailure(h)
            XCTAssertEqual(failed.publication.contentID, policyID)
            XCTAssertFalse(h.isPublished(policyID))

            // Before the retry, another device lists the same archive under the recording's file-name id.
            try await store([try await CatalogFixtures.entry(fileKey, hash: archiveHash)], seq: 6, on: h)
            let entry = if relists {
                try await h.publisher.list(failed.publication)
            } else {
                try await h.publisher.commit(try XCTUnwrap(failed.prepared))
            }

            XCTAssertEqual(entry.contentID, fileKey, "relists \(relists): the entry the catalog lists the archive as")
            XCTAssertEqual(entry.replaced, [], "relists \(relists)")
            XCTAssertEqual(h.published.contentIDs(sub: sub), [fileKey], "relists \(relists)")
            XCTAssertEqual(h.published.links(sub: sub), [fileKey: fileKey], "relists \(relists)")
            assertEqual(await h.puts().count, 1, "relists \(relists): only the failed one; the retry saved nothing")
        }
    }

    func testAKeyServiceThatCannotBeReachedInAReRunKeepsTheUpdateForARetry() async throws {
        let failures: [(String, any Error)] = [
            ("offline", URLError(.notConnectedToInternet)),
            ("503", KASRewrapError.httpError(503, "unavailable")),
        ]
        for (reason, unreachable) in failures {
            let h = await harness()
            // Another device saves during the upload, so the commit re-runs, and its rewrap fails.
            await h.stub.moveBaseBeforeNextV2Put(seq: 4, envelope: try await CatalogFixtures.envelope(listing: ["rec-x"]))
            h.sealer.failOpens(with: unreachable)

            let failed = try await commitFailure(h, reason)
            XCTAssertEqual(failed.error, .serviceUnreachable, reason)
            XCTAssertEqual(failed.publication.contentID, policyID, reason)
            let kept = try XCTUnwrap(failed.prepared, "\(reason): the update is kept")
            XCTAssertFalse(kept.isSpent, reason)

            // It answers again: the retry commits the kept update, merging onto the moved base, and pushes nothing.
            h.sealer.failOpens(with: nil)
            try await h.publisher.commit(kept)
            assertEqual(await h.pushes(), 1, "\(reason): the recording was pushed once")
            XCTAssertTrue(h.isPublished(policyID), reason)
            assertEqual(try await h.listed(), [policyID, "rec-x"], reason)
        }
    }

    func testARefusalAtAReRunKeepsTheUpdateAndNamesTheRecording() async throws {
        let h = await harness()
        // During the upload another device lists a recording this one has neither a manifest nor an archive for.
        let away = String(repeating: "99", count: 32)
        await h.stub.moveBaseBeforeNextV2Put(seq: 4, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-x", hash: away, title: "Away"),
        ]))

        let failed = try await commitFailure(h)
        XCTAssertEqual(failed.error, .missingManifest(title: "Away"))
        let kept = try XCTUnwrap(failed.prepared, "the update is kept")
        XCTAssertFalse(h.isPublished(policyID))

        // Once the manifest is here, the retry re-runs the prepare with the kept publication and pushes nothing again.
        try h.manifests.store(CatalogFixtures.recordingManifest, for: away)
        try await h.publisher.commit(kept)
        assertEqual(await h.pushes(), 1)
        XCTAssertTrue(h.isPublished(policyID))
        XCTAssertEqual(h.passkey.prompts.count, 2, "the first signature, then the retry's re-run")
    }

    // MARK: - Policy IDs and replaced archives

    func testPublishingAChangedArchiveReplacesItsEarlierEntriesAndMovesThisDevicesRecords() async throws {
        let earlier = CatalogFixtures.otherPolicyID
        let otherFile = CatalogContentID.fileKey(forRecordingFileName: "Recording 2.mov")
        let h = await harness()
        // The catalog lists the recording's earlier archive twice, under its file-name id and under a Policy ID this
        // device linked to the file, and another recording's entry, which this device linked to another file.
        try await store([
            try await CatalogFixtures.entry(fileKey, hash: CatalogFixtures.hashA),
            try await CatalogFixtures.entry(earlier, hash: CatalogFixtures.hashB),
            try await CatalogFixtures.entry("rec-other", hash: CatalogFixtures.hashC),
        ], on: h)
        h.published.record(sub: sub, contentID: fileKey, payloadHash: CatalogFixtures.hashA)
        h.published.record(sub: sub, contentID: earlier, payloadHash: CatalogFixtures.hashB, fileKey: fileKey)
        h.published.record(sub: sub, contentID: "rec-other", payloadHash: CatalogFixtures.hashC, fileKey: otherFile)

        let entry = try await published(h)

        XCTAssertEqual(entry.publication.contentID, policyID)
        XCTAssertEqual(entry.publication.replacing, [fileKey, earlier],
                       "the file-name id, then this device's links to the file")
        XCTAssertEqual(entry.contentID, policyID)
        XCTAssertEqual(entry.replaced, [fileKey, earlier])
        XCTAssertEqual(entry.sub, sub)
        assertEqual(await h.puts().count, 1, "listed and dropped in one update")
        XCTAssertEqual(h.passkey.prompts.count, 1, "one prompt")
        assertEqual(try await h.listed(), ["rec-other", policyID])
        // This device's records and links follow the catalog.
        XCTAssertEqual(h.published.contentIDs(sub: sub), ["rec-other", policyID])
        XCTAssertEqual(h.published.links(sub: sub), ["rec-other": otherFile, policyID: fileKey])

        // A removal forgets the link with the record.
        try await h.publisher.remove(contentID: policyID)
        XCTAssertEqual(h.published.contentIDs(sub: sub), ["rec-other"])
        XCTAssertEqual(h.published.links(sub: sub), ["rec-other": otherFile])
    }

    func testAnArchiveListedUnderItsFileNameIDKeepsThatEntryAndItsLink() async throws {
        let h = await harness()
        // The same archive (the same payload hash) is listed under the file-name id the file had before it was renamed.
        try await store([try await CatalogFixtures.entry(fileKey, hash: archiveHash)], on: h)

        let outcome = await h.publish(fileName: "Renamed.mov")
        let entry = try XCTUnwrap(outcome.entry, "\(outcome)")

        XCTAssertEqual(entry.publication.contentID, policyID, "what the publish asked to list")
        XCTAssertEqual(entry.contentID, fileKey, "what the catalog lists the archive as")
        XCTAssertEqual(entry.replaced, [])
        assertEqual(await h.puts().count, 0, "the catalog is left as it is")
        XCTAssertTrue(h.passkey.prompts.isEmpty, "nothing signed")
        XCTAssertEqual(h.published.contentIDs(sub: sub), [fileKey], "the record names the listed entry")
        XCTAssertEqual(h.published.links(sub: sub), [fileKey: CatalogContentID.fileKey(forRecordingFileName: "Renamed.mov")],
                       "the renamed file is linked to its entry")
        // The catalog lists these bytes and the node holds them: nothing is uploaded either.
        assertEqual(await h.pushes(), 0, "nothing pushed")
        let requests = await h.stub.requests
        XCTAssertFalse(requests.contains { $0.line == "POST /publish/sessions" }, "no publish session")
        // One question to the node, never answered from the URL cache: does it still hold the archive.
        let probes = requests.filter { $0.path.hasPrefix("/blobs/") }
        XCTAssertEqual(probes.map(\.line), [ingestPoll])
        XCTAssertEqual(probes.map(\.cachePolicy), [.reloadIgnoringLocalCacheData])
    }

    func testACatalogThatMovesAfterASkippedUploadIsMergedSignedAndSaved() async throws {
        let h = await harness()
        // The catalog lists the archive and the node holds it, so the upload is skipped. Right after the node says so,
        // another device removes the entry.
        try await store([
            try await CatalogFixtures.entry(policyID, hash: archiveHash),
            try await CatalogFixtures.entry("rec-other", hash: CatalogFixtures.hashC),
        ], on: h)
        await h.stub.moveBaseAfterNextBlobRead(seq: 4, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-other", hash: CatalogFixtures.hashC),
        ]))

        let entry = try await published(h)

        // The commit reads the pointer again, merges onto the moved catalog, signs and saves.
        XCTAssertEqual(entry.contentID, policyID)
        assertEqual(await h.pushes(), 0, "nothing pushed in this run")
        assertEqual(await h.lines().contains("POST /publish/sessions"), false)
        assertEqual(await h.puts().count, 1, "one save, onto the moved catalog")
        XCTAssertEqual(h.passkey.prompts.count, 1, "signed at the commit")
        assertEqual(try await h.listed(), ["rec-other", policyID])
        XCTAssertTrue(h.isPublished(policyID), "recorded as published")
        XCTAssertEqual(h.published.links(sub: sub), [policyID: fileKey])
    }

    func testANodeThatNoLongerHoldsASkippedArchiveRefusesTheSaveAndNothingIsRecorded() async throws {
        let h = await harness()
        try await store([try await CatalogFixtures.entry(policyID, hash: archiveHash)], on: h)
        // The upload is skipped, the catalog moves, and by the save the node no longer holds the archive.
        await h.stub.moveBaseAfterNextBlobRead(seq: 4, envelope: try await CatalogFixtures.envelope([]))
        await h.stub.failV2Puts(status: 422, error: "payload \(archiveHash) is not ingested", times: 1)

        let failed = try await commitFailure(h)

        XCTAssertEqual(failed.error, .payloadNotIngested)
        XCTAssertFalse(h.isPublished(policyID), "nothing recorded as published")
        XCTAssertEqual(h.published.links(sub: sub), [:])
        assertEqual(await h.pushes(), 0)
        assertEqual(try await h.listed(), [], "the catalog is as the other device left it")

        // Publishing again finds the archive unlisted, so it uploads it.
        _ = try await published(h)
        assertEqual(await h.pushes(), 1)
        XCTAssertTrue(h.isPublished(policyID))
    }

    func testASkippedUploadSendsNoOwnershipReadAndWaitsForNoOwner() async throws {
        // The catalog lists these bytes and the node serves them, so nothing is uploaded, on a node with publish
        // sessions and on one without. The requests that belong to an upload are not sent either.
        for sessions in [true, false] {
            let h = await harness { if !sessions { await $0.setSession(404, error: "") } }
            try await store([try await CatalogFixtures.entry(policyID, hash: archiveHash)], on: h)

            _ = try await published(h, "sessions \(sessions)")

            assertEqual(await h.lines().filter { !$0.hasPrefix("GET /v2/") && !$0.hasPrefix("GET /catalog-documents/") },
                        ["GET /node", ingestPoll], "sessions \(sessions)")
            assertEqual(await h.pushes(), 0, "sessions \(sessions)")
            XCTAssertEqual(h.passkey.prompts.count, 0, "sessions \(sessions): nothing to sign")
            XCTAssertEqual(h.deviceToken.calls, [], "sessions \(sessions): no device token is needed")
        }
    }

    func testAListedArchiveTheNodeNoLongerReportsIsUploadedAgain() async throws {
        for (reason, sizes) in [("no such blob", [nil, 10] as [Int64?]), ("another size", [7, 10])] {
            // The catalog lists the archive, but the node doesn't report it: the upload runs as for any publish.
            let h = await harness { await $0.setBlobSizes(sizes) }
            try await store([try await CatalogFixtures.entry(policyID, hash: archiveHash)], on: h)

            let entry = try await published(h, reason)

            XCTAssertEqual(entry.contentID, policyID, reason)
            assertEqual(await h.pushes(), 1, "\(reason): pushed again")
            let lines = await h.lines()
            XCTAssertTrue(lines.contains("POST /publish/sessions"), reason)
            XCTAssertEqual(lines.filter { $0 == ingestPoll }.count, 2, "\(reason): asked, then the ingest poll")
            assertEqual(await h.puts().count, 0, "\(reason): the catalog is left as it is")
        }

        // An archive the catalog doesn't list is uploaded without asking first.
        let h = await harness()
        _ = try await published(h)
        assertEqual(await h.pushes(), 1)
        let blobs = await h.stub.requests.filter { $0.path.hasPrefix("/blobs/") }
        XCTAssertEqual(blobs.map(\.cachePolicy), [.reloadIgnoringLocalCacheData], "only the ingest poll, past the URL cache")
    }

    // MARK: - Whose the recording is

    func testAnotherAccountsRecordingIsRefusedAfterThePromptAndBeforeAnySessionOrPush() async throws {
        // The node answers an ownership read only when it names a device.
        let h = await harness { await $0.requireDeviceToken() }
        await h.stub.setOwners(["another account"], payloadHash: archiveHash)
        var readsWhileOpen: Int?
        h.passkey.whileOpen = { readsWhileOpen = await h.ownerReads().count }

        let outcome = await h.publish()

        XCTAssertEqual(outcome.beforeCommit, .recordingBelongsToAnotherAccount(title: "Studio session"), "\(outcome)")
        // The read follows the prompt and the device token, and carries it. No session opens, and nothing is pushed or
        // saved.
        XCTAssertEqual(h.passkey.prompts.count, 1)
        XCTAssertEqual(readsWhileOpen, 0, "no ownership read while the passkey prompt is open")
        XCTAssertEqual(h.deviceToken.calls, [PublisherHarness.validToken], "one ask, for the read")
        assertEqual(await h.pushes(), 0)
        assertEqual(await h.lines(), ["GET /node", catalogRead, ownerRead])
        let read = try unwrapped(await h.ownerReads().first)
        XCTAssertEqual(read.headers["Authorization"], "Bearer \(PublisherHarness.validToken)")
        XCTAssertEqual(read.headers["X-Entity-Token"], "device-token-1")
        XCTAssertEqual(read.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(h.isPublished(policyID))
    }

    func testARefusedTokenAtTheOwnershipReadAsksForASignInBeforeAnySessionOrPush() async throws {
        let h = await harness { await $0.setOwnerRead(status: 401, error: "invalid token") }
        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, .signInExpired, "\(outcome)")
        assertEqual(await h.lines(), ["GET /node", catalogRead, ownerRead])
        assertEqual(await h.pushes(), 0)
    }

    func testAnOwnershipReadWithNoAnswerNeverStopsAPublish() async throws {
        // The session and the catalog update decide, so a read without an answer leaves the publish to them. After the
        // push the wait asks for its whole bound, since the node may answer the next read. A 403 ends the wait at its
        // first read: the next would meet the same decision.
        let wholeWait = 1 + Int(IrohPublisher.ownerTimeout / IrohPublisher.ownerPollDelay) + 1
        let cases: [(String, Int, (CatalogStub) async -> Void)] = [
            ("no route", wholeWait, { await $0.setOwnerRead(status: 404, error: "no route") }),
            ("502", wholeWait, { await $0.setOwnerRead(status: 502, error: "storage unavailable") }),
            ("503", wholeWait, { await $0.setOwnerRead(status: 503, error: "decision service unavailable") }),
            ("not permitted", 2, { await $0.setOwnerRead(status: 403, error: "publishing not permitted") }),
            ("unknown owner", wholeWait, { await $0.setOwners(["someone"], payloadHash: PublisherHarness.hash) }),
            ("transport", wholeWait, { await $0.dropOwnerReads() }),
        ]
        XCTAssertEqual(wholeWait, 17, "the read before the session, then sixteen")
        for (reason, expected, arrange) in cases {
            let h = await harness(arrange)
            _ = try await published(h, reason)
            assertEqual(await h.ownerReads().count, expected, reason)
            assertEqual(await h.lines().filter { $0 == "POST /publish/sessions" }.count, 1, reason)
            assertEqual(await h.pushes(), 1, reason)
            XCTAssertTrue(h.isPublished(policyID), reason)
        }
    }

    func testARecordingAnotherAccountClaimsDuringTheUploadIsNotSaved() async throws {
        let h = await harness()
        // Nobody's before the session; by the time the push is ingested, another account's.
        await h.stub.setOwners(["none", "another account"], payloadHash: archiveHash)

        let outcome = await h.publish()

        XCTAssertEqual(outcome.beforeCommit, .recordingBelongsToAnotherAccount(title: "Studio session"), "\(outcome)")
        assertEqual(await h.puts().count, 0, "no catalog is sent")
        XCTAssertFalse(h.isPublished(policyID))
    }

    // MARK: - The node's refusals of a catalog, by the entry they name

    /// A catalog of two other recordings, the first of them published from this device.
    private func removalHarness() async throws -> PublisherHarness {
        let h = await harness()
        try await store([
            try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA),
            try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB),
        ], on: h)
        h.published.record(sub: sub, contentID: "rec-a", payloadHash: CatalogFixtures.hashA)
        return h
    }

    func testAPayloadTheNodeDoesNotHoldReadsByWhoseItIs() async throws {
        // This publication's archive, after its upload.
        let own = await harness()
        await own.stub.failV2Puts(status: 422, error: "payload \(archiveHash) is not ingested", times: 1)
        assertEqual(try await commitFailure(own).error, .payloadNotIngested)
        XCTAssertFalse(own.isPublished(policyID))

        // Another entry's archive: the recording published is not blamed.
        let other = await harness()
        try await store([try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA)], on: other)
        await other.stub.failV2Puts(status: 422, error: "payload \(CatalogFixtures.hashA) is not ingested", times: 1)
        assertEqual(try await commitFailure(other).error, .otherEntryRefused)

        // A removal lists nothing, so whatever payload the node names is another entry's.
        let removing = try await removalHarness()
        await removing.stub.failV2Puts(status: 422, error: "payload \(CatalogFixtures.hashB) is not ingested", times: 1)
        let refused = await failure { try await removing.publisher.remove(contentID: "rec-a") }
        XCTAssertEqual(refused as? IrohPublishError, .otherEntryRefused)
        XCTAssertTrue(removing.isPublished("rec-a"), "still listed, so its record stays")
    }

    func testTheNodesOwnerRefusalsAtTheSaveReadByTheEntryTheyName() async throws {
        // The entry this publish lists, which another account owns by the time the catalog arrives.
        let own = await harness()
        await own.stub.setOwners(["none", "you", "another account"], payloadHash: archiveHash)
        let failed = try await commitFailure(own)
        XCTAssertEqual(failed.error, .recordingBelongsToAnotherAccount(title: "Studio session"))
        XCTAssertFalse(failed.error.asksForUpload)
        XCTAssertFalse(own.isPublished(policyID))
        let sent = try unwrapped(await own.puts().first)
        XCTAssertEqual(try sent.putBody().indexContentIDs, [policyID], "the node named the entry it was sent")

        // Another entry's recording: the one published is not blamed, and no upload is asked for.
        for (owner, reason) in [("another account", "owned"), ("none", "unowned")] {
            let other = await harness()
            try await store([try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA)], on: other)
            await other.stub.setOwners([owner], payloadHash: CatalogFixtures.hashA)
            let warned = try await commitFailure(other, reason)
            XCTAssertEqual(warned.error, .otherEntryRefused, reason)
            XCTAssertFalse(warned.error.asksForUpload, reason)

            // A removal lists nothing, so whatever the node names is another entry's.
            let removing = try await removalHarness()
            await removing.stub.setOwners([owner], payloadHash: CatalogFixtures.hashB)
            let refused = await failure(reason) { try await removing.publisher.remove(contentID: "rec-a") }
            XCTAssertEqual(refused as? IrohPublishError, .otherEntryRefused, reason)
            XCTAssertTrue(removing.isPublished("rec-a"), reason)
        }
    }

    func testTheNodesPolicyIDRefusalAtTheCommitNamesTheEntryListed() async throws {
        // The node holds a recording with another policy uuid under the payload hash.
        let h = await harness()
        await h.stub.setRecordingPolicyID(CatalogFixtures.otherPolicyID, payloadHash: archiveHash)
        assertEqual(try await commitFailure(h).error, .policyIDRefused)
        XCTAssertFalse(h.isPublished(policyID))
        XCTAssertEqual(h.published.links(sub: sub), [:])

        // The version refusal reads the same.
        let version = await harness()
        await version.stub.failV2Puts(status: 422, error: "entry \(policyID): a policy ID's version is 1", times: 1)
        assertEqual(try await commitFailure(version).error, .policyIDRefused)

        // Any other 422 names no entry.
        for refusal in ["invalid request: document", "payload is not ingested"] {
            let other = await harness { await $0.failV2Puts(status: 422, error: refusal, times: 1) }
            assertEqual(try await commitFailure(other, refusal).error, .notAccepted, refusal)
        }
    }

    func testTheNodesRefusalOfAnotherEntryBlamesNoRecordingAndLeavesItRemovable() async throws {
        let other = CatalogFixtures.otherPolicyID
        // The catalog lists an entry whose contentID is not its recording's Policy ID as the node reads it. The node
        // checks every entry of a catalog it is sent, in order, so it refuses the publish of another recording, and
        // names that entry. This device's manifest of that recording agrees with the entry, or the catalog's own check
        // would refuse the publish before the upload.
        let h = await harness()
        try h.manifests.store(CatalogFixtures.otherPolicyManifest, for: CatalogFixtures.hashB)
        try await store([
            try await CatalogFixtures.entry(other, hash: CatalogFixtures.hashB, manifest: CatalogFixtures.otherPolicyManifest),
            try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA),
        ], on: h)
        await h.stub.setRecordingPolicyID("33333333-3333-4333-8333-333333333333", payloadHash: CatalogFixtures.hashB)
        h.published.record(sub: sub, contentID: "rec-a", payloadHash: CatalogFixtures.hashA)

        let failed = try await commitFailure(h)
        XCTAssertEqual(failed.error, .otherEntryRefused, "the node named the other entry")
        XCTAssertFalse(h.isPublished(policyID))

        // The kept update meets the same refusal for the same entry.
        let again = await failure {
            try await h.publisher.commit(try XCTUnwrap(failed.prepared))
        }
        XCTAssertEqual((again as? CatalogCommitFailure)?.error, .otherEntryRefused)

        // The removal of another recording is refused for that entry too.
        let refused = await failure { try await h.publisher.remove(contentID: "rec-a") }
        XCTAssertEqual(refused as? IrohPublishError, .otherEntryRefused)
        XCTAssertTrue(h.isPublished("rec-a"), "still listed, so its record stays")

        // Removing the refused entry itself leaves a catalog the node takes.
        try await h.publisher.remove(contentID: other)
        assertEqual(try await h.listed(), ["rec-a"])
    }

    func testBlockedContentIsNeverReadAsAnArchiveToUpload() async throws {
        // The node's 403 names no entry, so no recording is blamed, and an upload repairs nothing.
        let h = await harness { await $0.failV2Puts(status: 403, error: "content is blocked", times: 1) }
        let failed = try await commitFailure(h)
        XCTAssertEqual(failed.error, .contentBlocked)
        XCTAssertFalse(failed.error.asksForUpload)
        XCTAssertFalse(h.isPublished(policyID))

        let removing = try await removalHarness()
        await removing.stub.failV2Puts(status: 403, error: "content is blocked", times: 1)
        let refused = await failure { try await removing.publisher.remove(contentID: "rec-a") }
        XCTAssertEqual(refused as? IrohPublishError, .contentBlocked)
    }

    // MARK: - Pushing the archive again

    func testAnArchiveTheNodeRecordedNoOwnerForIsPushedAgainThenTheKeptUpdateIsSaved() async throws {
        let h = await harness()
        // The node serves the blob and answers `none` for as long as it is asked.
        await h.stub.setOwners(["none"], payloadHash: archiveHash)

        let failed = try await commitFailure(h)
        XCTAssertEqual(failed.error, .recordingHasNoOwner)
        XCTAssertTrue(failed.error.asksForUpload)
        let kept = try XCTUnwrap(failed.prepared)
        XCTAssertFalse(kept.isSpent)
        XCTAssertFalse(h.isPublished(policyID))
        assertEqual(await h.ownerReads().count, 17, "one before the session, then the bounded wait")

        // The archive is pushed again; this time the node records the claim. The kept update is then saved with no
        // second prompt.
        await h.stub.setOwners(["none", "you"], payloadHash: archiveHash)
        let entry = try await h.uploadAgain(failed.publication, prepared: kept)

        XCTAssertEqual(entry.contentID, policyID)
        assertEqual(await h.pushes(), 2, "pushed again")
        XCTAssertEqual(h.passkey.prompts.count, 1, "the kept update needs no new signature")
        assertEqual(await h.lines().filter { $0 == "POST /publish/sessions" }.count, 2, "a session of its own")
        assertEqual(await h.ownerReads().count, 19, "asked whose the archive is again, and waited for the owner again")
        assertEqual(await h.puts().count, 2)
        assertEqual(try await h.listed(), [policyID])
        XCTAssertTrue(h.isPublished(policyID))
    }

    func testAManifestTheNodeDidNotStoreIsRepairedByPushingTheArchiveAgain() async throws {
        // A manifest the node stored and can't read is repaired the same way as one it never stored.
        for refusal in ["is not stored", "is unreadable"] {
            let h = await harness()
            await h.stub.failV2Puts(status: 422, error: "payload \(archiveHash) manifest \(refusal)", times: 1)

            let failed = try await commitFailure(h, refusal)
            XCTAssertEqual(failed.error, .manifestNotStored, refusal)
            XCTAssertTrue(failed.error.asksForUpload, refusal)
            XCTAssertFalse(h.isPublished(policyID), refusal)

            _ = try await h.uploadAgain(failed.publication, prepared: failed.prepared)

            assertEqual(await h.pushes(), 2, refusal)
            XCTAssertEqual(h.passkey.prompts.count, 1, refusal)
            XCTAssertTrue(h.isPublished(policyID), refusal)
        }

        // Another entry's manifest: the recording published is not blamed, and pushing it again would repair nothing.
        let other = await harness()
        await other.stub.failV2Puts(status: 422, error: "payload \(CatalogFixtures.hashA) manifest is not stored", times: 1)
        assertEqual(try await commitFailure(other).error, .otherEntryRefused)
    }

    func testANodeThatRefusesTheArchiveAfterAnotherPushTooThrowsTheSameFailure() async throws {
        let h = await harness()
        await h.stub.failV2Puts(status: 422, error: "payload \(archiveHash) manifest is unreadable", times: 2)
        let first = try await commitFailure(h)
        XCTAssertEqual(first.error, .manifestNotStored)

        let again = await failure { try await h.uploadAgain(first.publication, prepared: first.prepared) }

        XCTAssertEqual((again as? CatalogCommitFailure)?.error, .manifestNotStored)
        assertEqual(await h.pushes(), 2)
        XCTAssertFalse(h.isPublished(policyID))
    }

    func testAnUploadAgainWithNoKeptUpdateSignsBeforeItAsksForADeviceTokenOpensASessionOrPushes() async throws {
        let h = await harness()
        await h.stub.setOwners(["none"], payloadHash: archiveHash)
        let failed = try await commitFailure(h)

        // No update that can be sent: the publication is prepared afresh, so the prompt comes first, as in a publish.
        await h.stub.setOwners(["none", "you"], payloadHash: archiveHash)
        let before = await h.lines().count
        let askedBefore = h.deviceToken.calls.count
        var linesWhileOpen: [String]?
        var countsWhileOpen: [Int]?
        h.passkey.whileOpen = {
            linesWhileOpen = await h.lines(after: before)
            countsWhileOpen = [h.deviceToken.calls.count, await h.pushes()]
        }
        let entry = try await h.uploadAgain(failed.publication, prepared: nil)

        XCTAssertEqual(entry.contentID, policyID)
        XCTAssertEqual(h.passkey.prompts.count, 2, "a fresh update signs again")
        XCTAssertEqual(linesWhileOpen, ["GET /node", catalogRead], "no ownership read or session yet")
        XCTAssertEqual(countsWhileOpen, [askedBefore, 1], "no device token asked for and nothing pushed before the prompt")
        assertEqual(await h.lines(after: before), ["GET /node", catalogRead, ownerRead, "POST /publish/sessions", ingestPoll,
                                                   ownerRead, catalogRead, catalogPut])
        assertEqual(await h.pushes(), 2)
        XCTAssertTrue(h.isPublished(policyID))
    }

    /// A kept update, spent or not, is its own account's: another one signed in since gets no publication of it.
    func testAnUploadAgainIsForTheKeptUpdatesAccountAlone() async throws {
        let other = TestTokens.token(sub: TestTokens.owner, exp: PublisherHarness.expiry)
        for isSpent in [false, true] {
            // The account changes before the retry, or while its checks run.
            for isDuring in [false, true] {
                let context = "\(isSpent ? "spent" : "kept"), \(isDuring ? "during" : "before")"
                let switches = Slot(false)
                let session = Slot<Slot<String?>?>(nil)
                let h = PublisherHarness(for: self, everyone: { _ in
                    if switches.value { session.value?.value = other }
                    return false
                })
                session.value = h.session
                await h.stub.setBlobSizes([PublisherHarness.size])
                await h.stub.failV2Puts(status: 422, error: "payload \(archiveHash) manifest is not stored", times: 1)
                let failed = try await commitFailure(h, context)
                let kept = try XCTUnwrap(failed.prepared, context)
                if isSpent {
                    await h.stub.failV2Puts(status: 403, error: "passkey credential unknown", times: 1)
                    let refused = await failure(context) { _ = try await h.publisher.commit(kept) }
                    XCTAssertEqual((refused as? CatalogCommitFailure)?.error, .passkeyNotAccepted, context)
                }
                XCTAssertEqual(kept.isSpent, isSpent, context)
                let (lines, prompts, pushes) = (await h.lines().count, h.passkey.prompts.count, await h.pushes())

                if isDuring { switches.value = true } else { h.session.value = other }
                let refused = await failure(context) { _ = try await h.uploadAgain(failed.publication, prepared: kept) }

                XCTAssertEqual(refused as? IrohPublishError, .notSignedIn, context)
                assertEqual(await h.lines(after: lines), isDuring ? ["GET /node"] : [], context)
                XCTAssertEqual(h.passkey.prompts.count, prompts, context)
                assertEqual(await h.pushes(), pushes, context)
                XCTAssertFalse(h.isPublished(policyID), context)

                // The account is back.
                switches.value = false
                h.session.value = TestTokens.token(sub: TestTokens.sub, exp: PublisherHarness.expiry)
                _ = try await h.uploadAgain(failed.publication, prepared: kept)
                XCTAssertEqual(h.passkey.prompts.count, prompts + (isSpent ? 1 : 0), context)
                XCTAssertTrue(h.isPublished(policyID), context)
            }
        }
    }

    func testACancelledUploadAgainPushesNothingAndIsACancel() async throws {
        let h = await harness()
        await h.stub.setOwners(["none"], payloadHash: archiveHash)
        let failed = try await commitFailure(h)
        let before = await h.lines().count
        let askedBefore = h.deviceToken.calls.count

        // No update that can be sent, and the creator cancels the prompt of the fresh one. It is thrown as a publish's
        // cancelled prompt is, never as a failure of the commit, whose retry would send the catalog alone.
        h.passkey.behavior = .cancel
        let cancelled = await failure { try await h.uploadAgain(failed.publication, prepared: nil) }
        XCTAssertEqual(cancelled as? IrohPublishError, .signingCancelled)
        assertEqual(await h.lines(after: before), ["GET /node", catalogRead], "no ownership read, session or catalog")
        XCTAssertEqual(h.deviceToken.calls.count, askedBefore, "no device token")
        assertEqual(await h.pushes(), 1, "only the first publish's")
        XCTAssertFalse(h.isPublished(policyID))
    }

    func testAFailedUploadAgainSavesNothingAndIsAPublishFailure() async throws {
        let h = await harness()
        await h.stub.setOwners(["none"], payloadHash: archiveHash)
        let failed = try await commitFailure(h)
        XCTAssertEqual(failed.error, .recordingHasNoOwner)

        // The push fails: an `IrohPublishError`, as a publish's upload throws, and no catalog is sent.
        await h.node.setPushResult(.failure(URLError(.networkConnectionLost)))
        let push = await failure { try await h.uploadAgain(failed.publication, prepared: failed.prepared) }
        XCTAssertEqual(push as? IrohPublishError, .notAccepted)
        assertEqual(await h.puts().count, 1, "only the first publish's")

        // An archive that is no longer the one the publication names is not pushed at all.
        let changed = CatalogFixtures.publication(policyID, hash: archiveHash, size: 11)
        let pushes = await h.pushes()
        let refused = await failure("the archive changed") { try await h.uploadAgain(changed, prepared: nil) }
        XCTAssertEqual(refused as? IrohPublishError, .notAccepted)
        assertEqual(await h.pushes(), pushes)
        assertEqual(await h.puts().count, 1)
        XCTAssertFalse(h.isPublished(policyID))
    }

    // MARK: - An upload that fails after the signature

    func testAPushHashOtherThanTheArchivesSavesNothing() async throws {
        let h = await harness()
        await h.node.setPushResult(.success(String(repeating: "e", count: 64)))

        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, .notAccepted, "\(outcome)")
        XCTAssertEqual(h.passkey.prompts.count, 1, "signed before the upload")
        assertEqual(await h.lines().filter { $0.hasPrefix("GET /blobs/") }, [], "no ingest poll for the wrong hash")
        assertEqual(await h.puts().count, 0, "nothing saved")
        XCTAssertEqual(h.seqs.highest(sub: sub), 1, "the signed seq is used")
        XCTAssertFalse(h.isPublished(policyID))

        // Publish again signs again, above the used seq.
        await h.node.setPushResult(.success(archiveHash))
        _ = try await published(h)
        XCTAssertEqual(h.passkey.prompts.count, 2)
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 2)
    }

    func testAnUploadFailureAfterTheSignatureIsABeforeCommitFailure() async {
        let refused = await harness { await $0.setSession(403, error: "publishing entitlement required") }
        let failing = await harness()
        await failing.node.setPushResult(.failure(URLError(.timedOut)))
        let cases: [(String, IrohPublishError, PublisherHarness)] = [
            ("session refused", .entitlementRequired, refused), ("push failed", .notAccepted, failing),
        ]
        for (reason, expected, h) in cases {
            let outcome = await h.publish()
            XCTAssertEqual(outcome.beforeCommit, expected, "\(reason): the whole publish is the retry")
            XCTAssertEqual(h.passkey.prompts.count, 1, reason)
            assertEqual(await h.puts().count, 0, "\(reason): nothing saved")
            XCTAssertFalse(h.isPublished(policyID), reason)
        }
    }

    // MARK: - Listing and removing alone

    func testCatalogErrorsMapToPublishErrors() {
        let refused = StoredCatalogRefusal(kind: .outdated, sub: "sub", pointer: nil, known: KnownCatalog())
        let cases: [(any Error, IrohPublishError)] = [
            (CatalogTagError.signingCancelled, .signingCancelled),
            (CatalogTagError.signingFailed, .signingFailed),
            (CatalogTagError.wrongPasskey, .wrongPasskey),
            (CatalogTagError.passkeyRefused, .passkeyNotAccepted),
            (CatalogTagError.identityUnavailable, .identityUnreachable),
            (CatalogTagError.tokenExpired, .signInExpired),
            (CatalogTagError.notAuthenticated, .notSignedIn),
            (CatalogTagError.httpFailure(401, "unauthorized"), .signInExpired),
            // The catalog's second 409, in both of the node's wordings.
            (CatalogTagError.httpFailure(409, "seq must be greater than 9"), .catalogConflict),
            (CatalogTagError.httpFailure(409, "seq must be greater than the stored seq: another publish won"), .catalogConflict),
            // A base that moved again during the re-run's prompt.
            (CatalogTagError.baseMoved, .catalogConflict),
            // Only the catalog's conflict is a conflict: another 409 keeps its meaning, and so does `from(status:)`.
            (CatalogTagError.httpFailure(409, "conflict"), .notAccepted),
            (CatalogTagError.catalogUnreadable, .catalogUnreadable),
            (CatalogTagError.storedCatalogRefused(refused), .storedCatalogRefused(refused)),
            (CatalogTagError.storedCatalogOutOfReach(.unverified), .storedCatalogOutOfReach(.unverified)),
            (CatalogTagError.storedCatalogChanged, .storedCatalogChanged),
            (CatalogTagError.storedAudienceMismatch(.purchase), .storedAudienceMismatch(.purchase)),
            (CatalogTagError.catalogNeedsNewerApp, .catalogNeedsNewerApp),
            (CatalogTagError.outcomeUnknown, .outcomeUnknown),
            (CatalogTagError.httpFailure(502, "x"), .serviceUnreachable),
            (URLError(.timedOut), .serviceUnreachable),
        ]
        for (error, expected) in cases {
            XCTAssertEqual(IrohPublishError(catalogError: error), expected, "\(error)")
        }
        XCTAssertEqual(IrohPublishError.from(status: 409, message: "seq must be greater than 9"), .notAccepted)
    }

    /// An app that words what `publish` threw by this one initializer reads each failure as what it is, before the commit
    /// and at it.
    func testWhatAPublishThrowsReadsAsItself() async throws {
        let publication = CatalogFixtures.publication("rec-a")
        let errors: [IrohPublishError] = [
            .suspended, .notApproved, .outcomeUnknown, .catalogConflict, .entitlementRequired, .deviceNotVerified,
            .storedCatalogOutOfReach(.unverified), .recordingHasNoOwner, .manifestNotStored, .notSignedIn, .serviceUnreachable,
        ]
        for error in errors {
            let failure = CatalogCommitFailure(publication: publication, prepared: nil, error: error, account: sub)
            for listed in [nil, publication] {
                XCTAssertEqual(IrohPublishError(catalogError: failure, publication: listed), error)
                XCTAssertEqual(IrohPublishError(catalogError: error, publication: listed), error)
            }
        }

        // What emptying an account's catalog throws of its own: nothing is known, so another try can tell.
        XCTAssertEqual(IrohPublishError(catalogError: CatalogSessionUnknown()), .serviceUnreachable)

        // As the publisher throws them: the node's answer at the commit, the app's refusal there, and one before the prompt.
        let answers: [(status: Int, message: String, expected: IrohPublishError)] = [
            (403, "publishing suspended", .suspended), (403, "publishing entitlement required", .entitlementRequired),
            (403, "content is blocked", .contentBlocked), (503, "storage unavailable", .serviceUnreachable),
        ]
        for (status, message, expected) in answers {
            let h = await harness()
            await h.stub.failV2Puts(status: status, error: message, times: 1)
            let outcome = await h.publish()
            let thrown = try XCTUnwrap(outcome.atCommit, "\(outcome)")
            XCTAssertEqual(IrohPublishError(catalogError: thrown), expected, message)
        }
        let early = PublisherHarness(for: self, everyone: { _ in throw URLError(.timedOut) })
        let refused = await early.publish()
        XCTAssertEqual(IrohPublishError(catalogError: try XCTUnwrap(refused.beforeCommit, "\(refused)")), .everyoneUnchecked)
    }

    func testRemoveAfterASecondConflictNamesTheConflict() async throws {
        let h = await harness()
        try await h.publisher.list(CatalogFixtures.publication("rec-a"))
        await h.stub.failV2Puts(status: 409, error: "seq must be greater than 1", times: 2)

        let conflict = await failure { try await h.publisher.remove(contentID: "rec-a") }

        XCTAssertEqual(conflict as? IrohPublishError, .catalogConflict)
        XCTAssertTrue(h.isPublished("rec-a"), "the record is kept")
        assertEqual(await h.puts().count, 3, "one PUT for the listing, two for the removal")
    }

    func testRemoveCancelledKeepsTheRecord() async throws {
        let h = await harness()
        try await h.publisher.list(CatalogFixtures.publication("rec-a"))
        XCTAssertTrue(h.isPublished("rec-a"))

        h.passkey.behavior = .cancel
        let cancelled = await failure { try await h.publisher.remove(contentID: "rec-a") }
        XCTAssertEqual(cancelled as? IrohPublishError, .signingCancelled)
        XCTAssertTrue(h.isPublished("rec-a"))
        assertEqual(await h.puts().count, 1, "no PUT reaches the node after the cancel")
        XCTAssertEqual(h.passkey.prompts.count, 2)

        // Another try asks again, and a signature removes the entry and the record.
        h.passkey.behavior = .sign
        try await h.publisher.remove(contentID: "rec-a")
        XCTAssertFalse(h.isPublished("rec-a"))
    }

    func testListCancelledRecordsNothing() async throws {
        let h = await harness()
        h.passkey.behavior = .cancel
        let cancelled = await failure { try await h.publisher.list(CatalogFixtures.publication("rec-a")) }
        let failed = try XCTUnwrap(cancelled as? CatalogCommitFailure)
        XCTAssertEqual(failed.error, .signingCancelled)
        XCTAssertNil(failed.prepared, "nothing was signed")
        XCTAssertFalse(h.isPublished("rec-a"))
        assertEqual(await h.puts().count, 0)
    }

    func testListAndRemovePassThePhase() async throws {
        let h = await harness()
        let listing = Slot<[PublishPhase]>([])
        try await h.publisher.list(CatalogFixtures.publication("rec-a"), phase: { step in listing.change { $0.append(step) } })
        XCTAssertEqual(listing.value, [.readingCatalog, .signing, .saving])

        let removing = Slot<[CatalogUpdatePhase]>([])
        try await h.publisher.remove(contentID: "rec-a", phase: { step in removing.change { $0.append(step) } })
        XCTAssertEqual(removing.value, [.readingCatalog, .signing, .saving])
    }
}

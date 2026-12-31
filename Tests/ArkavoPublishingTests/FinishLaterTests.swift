import ArkavoCatalog
import Foundation
import XCTest
@testable import ArkavoPublishing

/// What a listing that is finished later, or a retry, is held to: the archive it is of is still the recording's newest one
/// and wasn't removed since, and what it replaces is what this device knows then, not what the kept value says.
@MainActor
final class FinishLaterTests: XCTestCase {
    private typealias Slot = PublisherHarness.Slot

    private let sub = TestTokens.sub
    private let policyID = CatalogFixtures.policyID
    private let newerPolicyID = CatalogFixtures.otherPolicyID
    private let newerHash = String(repeating: "e", count: 64)
    private let fileKey = CatalogContentID.fileKey(forRecordingFileName: PublisherHarness.fileName)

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

    private func harness() async -> PublisherHarness {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        return h
    }

    /// A publisher after a relaunch, over what `h` left; `newer` is one for the recording protected again.
    private func relaunched(_ h: PublisherHarness, newer: Bool = false) async -> PublisherHarness {
        guard newer else {
            return PublisherHarness(for: self, stub: h.stub, defaults: h.defaults, manifests: h.manifests)
        }
        let next = PublisherHarness(for: self, archiveHash: .success(newerHash),
                                    archiveManifest: .success(CatalogFixtures.otherPolicyManifest),
                                    stub: h.stub, defaults: h.defaults, manifests: h.manifests)
        await next.node.setPushResult(.success(newerHash))
        return next
    }

    /// A publish whose archive is on the node and whose update the node didn't take.
    private func uploadedOnly(_ h: PublisherHarness) async throws -> (failure: CatalogCommitFailure, unlisted: UnlistedPublication) {
        await h.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        let outcome = await h.publish()
        let failure = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        return (failure, failure.unlisted)
    }

    /// Every way to list `failed`'s archive later ends in `error`, with nothing pushed, signed or saved.
    private func assertRefused(_ h: PublisherHarness, _ failed: CatalogCommitFailure, _ error: IrohPublishError,
                               _ context: String = "", file: StaticString = #filePath, line: UInt = #line) async throws {
        let unlisted = failed.unlisted
        let kept = try XCTUnwrap(failed.prepared, file: file, line: line)
        let puts = await h.puts().count
        let listed = try await h.listed()
        let ways: [(String, () async throws -> PublishedEntry)] = [
            ("the kept value", { try await h.publisher.list(unlisted) }),
            ("the publication", { try await h.publisher.list(failed.publication) }),
            ("the update", { try await h.publisher.commit(kept) }),
            ("the archive again", { try await h.uploadAgain(failed.publication, prepared: kept) }),
            ("the archive again, signed afresh", { try await h.uploadAgain(failed.publication, prepared: nil) }),
        ]
        let (prompts, pushes) = (h.passkey.prompts.count, await h.pushes())
        for (way, list) in ways {
            let refused = await failure("\(context): \(way)", file: file, line: line) { try await list() }
            XCTAssertEqual(refused as? IrohPublishError, error, "\(context): \(way)", file: file, line: line)
        }
        XCTAssertEqual(h.passkey.prompts.count, prompts, context, file: file, line: line)
        assertEqual(await h.pushes(), pushes, context, file: file, line: line)
        assertEqual(await h.puts().count, puts, context, file: file, line: line)
        assertEqual(try await h.listed(), listed, context, file: file, line: line)
    }

    // MARK: - An ingest that outlasts its wait

    /// The node confirms the archive after the publish stopped waiting: what the failure kept lists it, across a relaunch,
    /// and one push stays one push.
    func testAnArchiveConfirmedAfterTheWaitIsListedWithoutAnotherPush() async throws {
        let h = PublisherHarness(for: self, ingestTimeout: 5)
        await h.stub.setBlobSizes([nil])
        let uploaded = Slot<[UnlistedPublication]>([])
        let outcome = await h.publish(onUploaded: { unlisted in uploaded.change { $0.append(unlisted) } })
        let failed = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        XCTAssertEqual(failed.error, .ingestUnconfirmed)
        XCTAssertEqual(uploaded.value, [failed.unlisted], "the value the app had from the upload")
        XCTAssertEqual(h.published.archives(sub: sub)[PublisherHarness.hash]?.state, .uploaded)
        let kept = try JSONDecoder().decode(UnlistedPublication.self, from: JSONEncoder().encode(failed.unlisted))

        // Still not there: nothing is signed or pushed, and the value lists it another time.
        let later = await relaunched(h)
        let early = await failure { try await later.publisher.list(kept) }
        XCTAssertEqual(early as? IrohPublishError, .payloadNotIngested)
        XCTAssertEqual(later.passkey.prompts.count, 0)
        assertEqual(try await later.listed(), nil)

        await h.stub.setBlobSizes([PublisherHarness.size])
        let entry = try await later.publisher.list(kept)

        XCTAssertEqual(entry.contentID, policyID)
        assertEqual(try await later.listed(), [policyID])
        assertEqual(await h.pushes(), 1)
        assertEqual(await later.pushes(), 0, "uploaded again")
        XCTAssertEqual(later.published.links(sub: sub), [policyID: fileKey])
    }

    /// The same in the app that ran the publish, once the node holds the archive: the signed update is sent as it is.
    func testTheKeptUpdateListsAnArchiveConfirmedAfterTheWait() async throws {
        let h = PublisherHarness(for: self, ingestTimeout: 5)
        await h.stub.setBlobSizes([nil])
        let outcome = await h.publish()
        let kept = try XCTUnwrap(outcome.atCommit?.prepared, "\(outcome)")
        await h.stub.setBlobSizes([PublisherHarness.size])

        let entry = try await h.publisher.commit(kept)

        XCTAssertEqual(entry.contentID, policyID)
        assertEqual(try await h.listed(), [policyID])
        assertEqual(await h.pushes(), 1)
        XCTAssertEqual(h.passkey.prompts.count, 1, "no other signature")
    }

    /// Another account signed in during the wait: the update is kept for the one that published.
    func testASessionThatChangedInTheIngestWaitKeepsTheUpdate() async throws {
        let h = PublisherHarness(for: self, ingestTimeout: 5)
        await h.stub.setBlobSizes([nil])
        let session = h.session
        h.clock.onSleep { session.value = nil }
        let outcome = await h.publish()
        let failed = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        XCTAssertEqual(failed.error, .notSignedIn)
        XCTAssertNotNil(failed.prepared)
        assertEqual(await h.puts().count, 0)
    }

    // MARK: - A newer archive

    /// The first archive was uploaded and not listed, the recording was protected again, and that archive was published.
    func testAnEarlierArchiveIsNotListedBesideTheOneThatFollowedIt() async throws {
        let h = await harness()
        let (failed, _) = try await uploadedOnly(h)

        let newer = await relaunched(h, newer: true)
        let outcome = await newer.publish()
        XCTAssertEqual(outcome.entry?.contentID, newerPolicyID, "\(outcome)")

        try await assertRefused(h, failed, .newerArchiveUploaded)
        assertEqual(try await h.listed(), [newerPolicyID])
    }

    /// The same when the later archive isn't listed yet either: that one is the one to finish.
    func testOfTwoUploadsTheLaterOneIsTheOneToList() async throws {
        let h = await harness()
        let (first, _) = try await uploadedOnly(h)
        let newer = await relaunched(h, newer: true)
        let (_, second) = try await uploadedOnly(newer)

        try await assertRefused(h, first, .newerArchiveUploaded)
        let entry = try await newer.publisher.list(second)
        XCTAssertEqual(entry.contentID, newerPolicyID)
        assertEqual(try await h.listed(), [newerPolicyID])

        // The creator goes back to the first archive: a publish, which makes it the newest one.
        let again = await relaunched(h)
        let outcome = await again.publish()
        XCTAssertNotNil(outcome.entry, "\(outcome)")
        assertEqual(try await h.listed(), [policyID])
        let refused = await failure { try await newer.publisher.list(second) }
        XCTAssertEqual(refused as? IrohPublishError, .newerArchiveUploaded)
    }

    // MARK: - A removal

    /// The app kept the value of a publish that listed its archive, and the creator removed the recording since.
    func testARemovedRecordingIsNotListedAgain() async throws {
        typealias Removal = (name: String, work: (PublisherHarness) async throws -> Void)
        let removals: [Removal] = [
            ("from this device", { try await $0.publisher.remove(contentID: self.policyID) }),
            ("with the whole catalog", { h in assertEqual(try await h.publisher.clearCatalog(of: self.sub), true) }),
            ("from another device, seen here", { h in
                await h.stub.setPointer(seq: 9, envelope: try await CatalogFixtures.envelope([]))
                _ = try await h.publisher.liveCatalog()
                XCTAssertFalse(h.isPublished(self.policyID))
            }),
        ]
        for removal in removals {
            let h = await harness()
            let (failed, unlisted) = try await uploadedOnly(h)
            try await h.publisher.list(unlisted)
            XCTAssertTrue(h.isPublished(policyID), removal.name)
            try await removal.work(h)

            try await assertRefused(h, failed, .removedSinceUpload, removal.name)

            // Publishing it is the creator's say that it is to be listed.
            let outcome = await relaunched(h).publish()
            XCTAssertNotNil(outcome.entry, "\(removal.name): \(outcome)")
            assertEqual(try await h.listed(), [policyID], removal.name)
        }
    }

    /// Another device removed it, and this one hasn't seen that yet: the catalog says so when the listing is merged.
    func testARecordingAnotherDeviceRemovedIsNotListedAgain() async throws {
        let h = await harness()
        let (_, unlisted) = try await uploadedOnly(h)
        try await h.publisher.list(unlisted)
        let prompts = h.passkey.prompts.count

        // Still listed: there is nothing to do, and nothing to sign.
        let entry = try await h.publisher.list(unlisted)
        XCTAssertEqual(entry.contentID, policyID)
        XCTAssertEqual(h.passkey.prompts.count, prompts)

        await h.stub.setPointer(seq: 9, envelope: try await CatalogFixtures.envelope([]))
        let approvals = h.approval.calls.count
        let refused = await failure { try await h.publisher.list(unlisted) }
        XCTAssertEqual(refused as? IrohPublishError, .removedSinceUpload)
        XCTAssertEqual(h.passkey.prompts.count, prompts)
        XCTAssertEqual(h.approval.calls.count, approvals, "the app isn't asked about it either")
        assertEqual(try await h.listed(), [])
    }

    /// It is listed still, and the catalog can be opened to everyone since: that signature lists nothing anew.
    func testAListedArchiveIsSignedForWhenItsCatalogOpens() async throws {
        let official = try XCTUnwrap(CatalogAudience.officialAttribute(subject: sub))
        let manifest = CatalogFixtures.recordingManifest(attributes: [official, CatalogFixtures.campaignFQN], policyID: policyID)
        let h = PublisherHarness(for: self, archiveManifest: .success(manifest), everyone: { _ in true },
                                 paidInEveryoneCatalog: true)
        await h.stub.setBlobSizes([PublisherHarness.size])
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-members", hash: CatalogFixtures.hashA),
        ]))
        let (_, unlisted) = try await uploadedOnly(h)
        try await h.publisher.list(unlisted)
        assertEqual(try await h.catalog.storedAudience().kind, .campaign, "another recording is for members still")
        try await h.publisher.remove(contentID: "rec-members")
        let prompts = h.passkey.prompts.count

        let entry = try await h.publisher.list(unlisted)
        XCTAssertEqual(entry.contentID, policyID)
        XCTAssertEqual(h.passkey.prompts.count, prompts + 1)
        assertEqual(try await h.catalog.storedAudience().kind, .everyone)
        assertEqual(try await h.listed(), [policyID])
    }

    /// The earlier archive's entry was removed while the later one waited to be listed: it is one recording.
    func testARecordingRemovedWhileItsNextArchiveWaitedIsNotListedAgain() async throws {
        let h = await harness()
        let first = await h.publish()
        XCTAssertNotNil(first.entry, "\(first)")
        let newer = await relaunched(h, newer: true)
        let (failed, _) = try await uploadedOnly(newer)
        try await newer.publisher.remove(contentID: policyID)
        try await assertRefused(newer, failed, .removedSinceUpload)
        assertEqual(try await h.listed(), [])
    }

    /// The removal can come while the update waits too: a commit that has to sign again is held to it.
    func testARemovalBeforeAnotherSignatureIsHeeded() async throws {
        let h = await harness()
        let published = h.published
        let (sub, policyID, stub) = (self.sub, self.policyID, h.stub)
        await h.stub.moveBaseBeforeNextV2Put(seq: 9, envelope: try await CatalogFixtures.envelope([]))
        h.wire.before { request in
            // The update is on its way when the recording is removed, and it is refused for its base.
            if request.httpMethod == "PUT" { published.forget(sub: sub, contentID: policyID) }
        }
        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, .removedSinceUpload, "\(outcome)")
        XCTAssertEqual(h.passkey.prompts.count, 1)
        assertEqual(try await stub.currentCatalog()?.entries.count, 0)
    }

    // MARK: - An older catalog, or none

    /// `failed`'s refusal of the stored catalog.
    private func refusal(_ failed: (any Error)?) throws -> StoredCatalogRefusal {
        let error = try XCTUnwrap(failed as? CatalogCommitFailure).error
        guard case .storedCatalogRefused(let refusal) = error else { throw try XCTUnwrap(failed) }
        return refusal
    }

    /// The node has an older catalog again, or none, and the creator goes on from that. What was listed since is on the node
    /// still: one push stays one push.
    func testWhatAnAcceptedCatalogLacksIsListedWithoutAnotherUpload() async throws {
        for kind in [StoredCatalogRefusal.Kind.outdated, .missing] {
            for readsFirst in [false, true] {
                let context = "\(kind), \(readsFirst ? "read" : "not read") before"
                let h = await harness()
                let older = try await CatalogFixtures.envelope(listing: ["rec-other"])
                await h.stub.setPointer(seq: 3, envelope: older)
                let (_, unlisted) = try await uploadedOnly(h)
                try await h.publisher.list(unlisted)
                assertEqual(await h.pushes(), 1)

                let back = PublisherHarness(for: self, stub: CatalogStub(sub: sub), defaults: h.defaults, manifests: h.manifests)
                await back.stub.setBlobSizes([PublisherHarness.size])
                if kind == .outdated { await back.stub.setPointer(seq: 3, envelope: older) }
                let refused = try refusal(await failure { try await back.publisher.list(unlisted) })
                XCTAssertEqual(refused.kind, kind)
                XCTAssertEqual(h.published.archives(sub: sub)[PublisherHarness.hash]?.state, .listed)

                try await back.publisher.acceptStoredCatalog(refused, unverified: false, outdated: kind == .outdated)
                if readsFirst {
                    _ = try await back.publisher.liveCatalog()
                    XCTAssertFalse(back.isPublished(policyID), context)
                }
                let entry = try await back.publisher.list(unlisted)

                XCTAssertEqual(entry.contentID, policyID, context)
                assertEqual(try await back.listed(), kind == .outdated ? ["rec-other", policyID] : [policyID], context)
                assertEqual(await back.pushes(), 0, "\(context): uploaded again")
                XCTAssertEqual(back.passkey.prompts.count, 1, context)
                XCTAssertEqual(back.published.links(sub: sub), [policyID: fileKey], context)

                // A removal from then on is one.
                try await back.publisher.remove(contentID: policyID)
                let removed = await failure { try await back.publisher.list(unlisted) }
                XCTAssertEqual(removed as? IrohPublishError, .removedSinceUpload, context)
            }
        }
    }

    /// A catalog that can't be verified and is no older than the known one lacks what was removed: that isn't given up.
    func testACatalogAcceptedAsUnverifiedGivesUpNothingListed() async throws {
        let h = await harness()
        let (_, unlisted) = try await uploadedOnly(h)
        try await h.publisher.list(unlisted)
        await h.stub.setPointer(seq: 9, envelope: try await CatalogFixtures.envelope([]))
        h.identityKeys.set(.notListed)
        let refused = try refusal(await failure { try await h.publisher.list(unlisted) })
        XCTAssertEqual(refused.kind, .unverified)
        try await h.publisher.acceptStoredCatalog(refused, unverified: true, outdated: false)
        let removed = await failure { try await h.publisher.list(unlisted) }
        XCTAssertEqual(removed as? IrohPublishError, .removedSinceUpload)
        XCTAssertEqual(h.published.archives(sub: sub)[PublisherHarness.hash]?.state, .listed)
    }

    /// The recording's earlier archive was listed and the later one waited: a catalog without either removed neither.
    func testAnUploadThatWaitedIsListedOnceTheCreatorGoesOnFromNoCatalog() async throws {
        let h = await harness()
        let first = await h.publish()
        XCTAssertNotNil(first.entry, "\(first)")
        let newer = await relaunched(h, newer: true)
        let (_, waiting) = try await uploadedOnly(newer)

        let back = PublisherHarness(for: self, stub: CatalogStub(sub: sub), defaults: h.defaults, manifests: h.manifests)
        await back.stub.setBlobSizes([PublisherHarness.size])
        let refused = try refusal(await failure { try await back.publisher.list(waiting) })
        XCTAssertEqual(refused.kind, .missing)
        try await back.publisher.acceptStoredCatalog(refused, unverified: false, outdated: false)
        _ = try await back.publisher.liveCatalog()
        XCTAssertEqual(back.published.archives(sub: sub).mapValues(\.state),
                       [PublisherHarness.hash: .superseded, newerHash: .uploaded])

        let entry = try await back.publisher.list(waiting)
        XCTAssertEqual(entry.contentID, newerPolicyID)
        assertEqual(try await back.listed(), [newerPolicyID])
        assertEqual(await back.pushes(), 0)
    }

    /// The older catalog lists the recording's earlier archive, whose link went when the later one replaced it.
    func testAnAcceptedCatalogsEarlierArchiveIsReplacedAgain() async throws {
        for publishesAgain in [false, true] {
            let h = await harness()
            let first = await h.publish()
            XCTAssertNotNil(first.entry, "\(first)")
            let envelope = await h.stub.currentEnvelope
            let (older, seq) = (try XCTUnwrap(envelope), try unwrapped(await h.stub.v2Pointer?.seq))
            let newer = await relaunched(h, newer: true)
            let (_, unlisted) = try await uploadedOnly(newer)
            try await newer.publisher.list(unlisted)
            assertEqual(try await h.listed(), [newerPolicyID])

            await h.stub.setPointer(seq: seq, envelope: older)
            let refused = try refusal(await failure { try await newer.publisher.list(unlisted) })
            try await newer.publisher.acceptStoredCatalog(refused, unverified: false, outdated: true)
            let replaced: [String]?
            if publishesAgain {
                replaced = await newer.publish().entry?.replaced
            } else {
                replaced = try await newer.publisher.list(unlisted).replaced
            }
            XCTAssertEqual(replaced, [policyID], "publishes again \(publishesAgain)")
            assertEqual(try await h.listed(), [newerPolicyID], "one recording, one entry")
        }
    }

    /// A recording listed here and in the older catalog, which the creator goes on from: another device can still remove it.
    private func backToACatalogThatListsIt() async throws
        -> (back: PublisherHarness, unlisted: UnlistedPublication, refusal: StoredCatalogRefusal) {
        let h = await harness()
        let (_, unlisted) = try await uploadedOnly(h)
        try await h.publisher.list(unlisted)
        let envelope = await h.stub.currentEnvelope
        let (older, seq) = (try XCTUnwrap(envelope), try unwrapped(await h.stub.v2Pointer?.seq))
        await h.stub.setPointer(seq: seq + 5, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-other", hash: CatalogFixtures.hashA),
            try await CatalogFixtures.entry(policyID, hash: PublisherHarness.hash),
        ]))
        _ = try await h.publisher.liveCatalog()
        XCTAssertTrue(h.isPublished(policyID))

        await h.stub.setPointer(seq: seq, envelope: older)
        let refused = await failure { try await h.publisher.liveCatalog() }
        guard case .storedCatalogRefused(let refusal)? = refused as? CatalogTagError else { throw try XCTUnwrap(refused) }
        XCTAssertEqual(refusal.kind, .outdated)
        return (h, unlisted, refusal)
    }

    /// Another device takes everything out of the catalog, after which the kept value lists nothing again.
    private func assertARemovalElsewhereCounts(_ h: PublisherHarness, _ unlisted: UnlistedPublication, seq: UInt64,
                                               reads: Bool, _ context: String) async throws {
        await h.stub.setPointer(seq: seq, envelope: try await CatalogFixtures.envelope([]))
        if reads {
            _ = try await h.publisher.liveCatalog()
            XCTAssertFalse(h.isPublished(policyID), context)
        }
        let prompts = h.passkey.prompts.count
        let removed = await failure(context) { try await h.publisher.list(unlisted) }
        XCTAssertEqual(removed as? IrohPublishError, .removedSinceUpload, context)
        XCTAssertEqual(h.passkey.prompts.count, prompts, context)
        assertEqual(try await h.listed(), [], context)
    }

    /// The accepted catalog lists the recording, so its going from there later is a removal.
    func testARemovalAfterAnAcceptedCatalogThatListsTheRecordingIsHeeded() async throws {
        for reads in [false, true] {
            let (h, unlisted, refusal) = try await backToACatalogThatListsIt()
            try await h.publisher.acceptStoredCatalog(refusal, unverified: false, outdated: true)
            let note = try XCTUnwrap(h.published.archives(sub: sub)[PublisherHarness.hash])
            XCTAssertEqual(note, .init(state: .listed, contentID: policyID, fileKey: fileKey, change: note.change))
            try await assertARemovalElsewhereCounts(h, unlisted, seq: 40, reads: reads, "read before: \(reads)")
        }
    }

    /// The app ends once the acceptance is recorded and before the notes follow it: the next run makes up for it, whatever
    /// it does first.
    func testAnAcceptanceCutShortIsNotedByTheNextRun() async throws {
        for listsIt in [true, false] {
            for reads in [false, true] {
                let context = "lists it: \(listsIt), reads: \(reads)"
                let (h, unlisted, refusal): (PublisherHarness, UnlistedPublication, StoredCatalogRefusal)
                if listsIt {
                    (h, unlisted, refusal) = try await backToACatalogThatListsIt()
                } else {
                    h = await harness()
                    let older = try await CatalogFixtures.envelope(listing: ["rec-other"])
                    await h.stub.setPointer(seq: 3, envelope: older)
                    (_, unlisted) = try await uploadedOnly(h)
                    try await h.publisher.list(unlisted)
                    await h.stub.setPointer(seq: 3, envelope: older)
                    refusal = try self.refusal(await failure { try await h.publisher.list(unlisted) })
                }
                let published = h.published
                try await h.catalog.acceptStoredCatalog(refusal, unverified: false, outdated: true, note: {
                    published.note(sub: refusal.sub, listed: $0, onceAccepted: refusal.answer)
                })
                let next = await relaunched(h)
                XCTAssertEqual(next.published.archives(sub: sub)[PublisherHarness.hash]?.state, .listed, context)

                if listsIt {
                    try await assertARemovalElsewhereCounts(next, unlisted, seq: 40, reads: reads, context)
                } else {
                    if reads { _ = try await next.publisher.liveCatalog() }
                    let entry = try await next.publisher.list(unlisted)
                    XCTAssertEqual(entry.contentID, policyID, context)
                    assertEqual(try await next.listed(), ["rec-other", policyID], context)
                    assertEqual(await next.pushes(), 0, "\(context): uploaded again")
                }
            }
        }
    }

    /// `h`'s publisher, whose recording was listed, goes on from an older catalog without it, and the app ends once that is
    /// recorded and before the notes follow it.
    private func acceptanceCutShort(_ h: PublisherHarness, older: Data) async throws {
        await h.stub.setPointer(seq: 3, envelope: older)
        let refused = await failure { try await h.publisher.liveCatalog() }
        guard case .storedCatalogRefused(let refusal)? = refused as? CatalogTagError else { throw try XCTUnwrap(refused) }
        let published = h.published
        try await h.catalog.acceptStoredCatalog(refusal, unverified: false, outdated: true, note: {
            published.note(sub: refusal.sub, listed: $0, onceAccepted: refusal.answer)
        })
        XCTAssertEqual(h.published.archives(sub: sub)[PublisherHarness.hash]?.state, .listed)
    }

    /// Each retry of the next run makes up for it by itself: what was listed was given up, and isn't one that was removed.
    func testEachRetryMakesUpForAnAcceptanceCutShort() async throws {
        let ways: [(String, (PublisherHarness, CatalogCommitFailure) async throws -> PublishedEntry)] = [
            ("the publication", { try await $0.publisher.list($1.publication) }),
            // It was signed for another catalog than the older one, so the commit has to sign again.
            ("the update", { try await $0.publisher.commit(try XCTUnwrap($1.prepared)) }),
            ("the archive again", { try await $0.uploadAgain($1.publication, prepared: nil) }),
        ]
        for (way, retry) in ways {
            let h = await harness()
            await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope(listing: ["rec-other"]))
            let (failed, unlisted) = try await uploadedOnly(h)
            try await h.publisher.list(unlisted)
            try await acceptanceCutShort(h, older: try await CatalogFixtures.envelope(listing: ["rec-third"]))

            let next = await relaunched(h)
            let entry = try await retry(next, failed)
            XCTAssertEqual(entry.contentID, policyID, way)
            assertEqual(try await next.listed(), ["rec-third", policyID], way)
        }
    }

    /// The same for a publish of the recording's next archive: the earlier one wasn't removed, so the catalog without it says
    /// nothing about this one.
    func testAPublishMakesUpForAnAcceptanceCutShort() async throws {
        let h = await harness()
        let older = try await CatalogFixtures.envelope(listing: ["rec-other"])
        await h.stub.setPointer(seq: 3, envelope: older)
        let first = await h.publish()
        XCTAssertNotNil(first.entry, "\(first)")
        try await acceptanceCutShort(h, older: older)

        let newer = await relaunched(h, newer: true)
        let (_, waiting) = try await uploadedOnly(newer)
        XCTAssertEqual(newer.published.archives(sub: sub).mapValues(\.state),
                       [PublisherHarness.hash: .superseded, newerHash: .givenUp])
        _ = try await newer.publisher.liveCatalog()
        let entry = try await newer.publisher.list(waiting)
        XCTAssertEqual(entry.contentID, newerPolicyID)
        assertEqual(try await newer.listed(), ["rec-other", newerPolicyID])
    }

    /// The app ends before the acceptance is recorded: nothing was accepted, and nothing is given up.
    func testAnAcceptanceThatWasNotRecordedGivesUpNothing() async throws {
        let h = await harness()
        let older = try await CatalogFixtures.envelope(listing: ["rec-other"])
        await h.stub.setPointer(seq: 3, envelope: older)
        let (_, unlisted) = try await uploadedOnly(h)
        try await h.publisher.list(unlisted)
        await h.stub.setPointer(seq: 3, envelope: older)
        let refusal = try refusal(await failure { try await h.publisher.list(unlisted) })
        h.published.note(sub: sub, listed: ["rec-other"], onceAccepted: refusal.answer)

        let next = await relaunched(h)
        let again = try self.refusal(await failure { try await next.publisher.list(unlisted) })
        XCTAssertEqual(again, refusal)
        XCTAssertEqual(next.published.archives(sub: sub)[PublisherHarness.hash]?.state, .listed)
        try await assertARemovalElsewhereCounts(next, unlisted, seq: 40, reads: false, "removed elsewhere")
    }

    /// An older catalog that can't be read now isn't accepted: nobody knows what it lists.
    func testAnOlderCatalogThatCannotBeReadIsNotAccepted() async throws {
        let (h, _, refusal) = try await backToACatalogThatListsIt()
        let before = h.published.archives(sub: sub)
        h.wire.instead { request in
            guard request.url?.path.hasPrefix("/catalog-documents/") == true else { return nil }
            return .whole(Data(), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }
        let refused = await failure {
            try await h.publisher.acceptStoredCatalog(refusal, unverified: false, outdated: true)
        }
        XCTAssertEqual(refused as? CatalogTagError, .catalogUnreadable)
        XCTAssertEqual(h.published.archives(sub: sub), before)
        h.wire.instead { _ in nil }
        let again = await failure { try await h.publisher.liveCatalog() }
        XCTAssertEqual(again as? CatalogTagError, .storedCatalogRefused(refusal))
    }

    /// An older catalog that never opens: each read refuses it, accepting it fails, and it can't be emptied. Another device's
    /// next catalog ends that.
    func testAnOlderCatalogThatNeverOpensIsLeftOnceAnotherDeviceSavesOne() async throws {
        let h = await harness()
        let first = await h.publish()
        XCTAssertNotNil(first.entry, "\(first)")
        await h.stub.setPointer(seq: 40, envelope: try await CatalogFixtures.envelope(listing: ["rec-other"]))
        _ = try await h.publisher.liveCatalog()
        await h.stub.setPointer(seq: 3, envelope: Data("no envelope".utf8))
        let prompts = h.passkey.prompts.count
        for _ in 0..<2 {
            let refused = await failure { try await h.publisher.liveCatalog() }
            guard case .storedCatalogRefused(let refusal)? = refused as? CatalogTagError else { throw try XCTUnwrap(refused) }
            let accepting = await failure {
                try await h.publisher.acceptStoredCatalog(refusal, unverified: false, outdated: true)
            }
            XCTAssertEqual(accepting as? CatalogTagError, .catalogUnreadable)
            let clearing = await failure { try await h.publisher.clearCatalog(of: sub) }
            XCTAssertEqual(clearing as? IrohPublishError, .catalogUnopenable)
        }
        XCTAssertEqual(h.passkey.prompts.count, prompts, "nothing signed")

        await h.stub.setPointer(seq: 41, envelope: try await CatalogFixtures.envelope(listing: ["rec-third"]))
        let live = try await h.publisher.liveCatalog()
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-third"])
    }

    /// A publish ends while the live catalog is read: the older answer says nothing about it.
    func testAReadThatAPublishOvertakesTakesNothingFromIt() async throws {
        let h = await harness()
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope(listing: ["rec-other"]))
        let outcomes = Slot<[PublisherHarness.Outcome]>([])
        let live = try await h.publisher.liveCatalog(onPointer: { _ in
            let outcome = await h.publish()
            outcomes.change { $0.append(outcome) }
        })
        XCTAssertNotNil(outcomes.value.first?.entry, "\(outcomes.value)")
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-other"])
        XCTAssertTrue(h.isPublished(policyID))
        XCTAssertEqual(h.published.links(sub: sub), [policyID: fileKey])
        XCTAssertEqual(h.published.archives(sub: sub)[PublisherHarness.hash]?.state, .listed)
    }

    /// Another device removed the recording, and the creator publishes the same archive again while the catalog without it is
    /// read. Everything this device keeps of it is as it was before the read, and still the read takes nothing away.
    func testAReadThatThePublishOfAListedArchiveOvertakesTakesNothingFromIt() async throws {
        let h = await harness()
        let first = await h.publish()
        XCTAssertNotNil(first.entry, "\(first)")
        await h.stub.setPointer(seq: 40, envelope: try await CatalogFixtures.envelope(listing: ["rec-other"]))
        let before = h.published.archives(sub: sub)[PublisherHarness.hash]

        let outcomes = Slot<[PublisherHarness.Outcome]>([])
        let live = try await h.publisher.liveCatalog(onPointer: { _ in
            let outcome = await h.publish()
            outcomes.change { $0.append(outcome) }
        })
        XCTAssertNotNil(outcomes.value.first?.entry, "\(outcomes.value)")
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-other"])
        assertEqual(try await h.listed(), ["rec-other", policyID])
        XCTAssertTrue(h.isPublished(policyID))
        XCTAssertEqual(h.published.links(sub: sub), [policyID: fileKey])
        let after = h.published.archives(sub: sub)[PublisherHarness.hash]
        XCTAssertEqual(after?.state, .listed)
        XCTAssertEqual(before?.state, .listed)

        // The next removal elsewhere is heeded.
        await h.stub.setPointer(seq: 80, envelope: try await CatalogFixtures.envelope([]))
        _ = try await h.publisher.liveCatalog()
        XCTAssertFalse(h.isPublished(policyID))
        XCTAssertEqual(h.published.links(sub: sub), [:])
        XCTAssertEqual(h.published.archives(sub: sub)[PublisherHarness.hash]?.state, .removed)
    }

    /// This device listed the recording, another one removed it, and this one hasn't read since: `newer` is a publisher of
    /// the same archive, or of the recording protected again.
    private func removedElsewhereUnread(newer: Bool) async throws -> PublisherHarness {
        let h = await harness()
        let first = await h.publish()
        XCTAssertNotNil(first.entry, "\(first)")
        await h.stub.setPointer(seq: 40, envelope: try await CatalogFixtures.envelope(listing: ["rec-other"]))
        return await relaunched(h, newer: newer)
    }

    /// The removal came before the upload, so the read that notices it says nothing about the upload.
    func testAnUploadAfterAnUnnoticedRemovalCanBeFinishedLater() async throws {
        for newer in [false, true] {
            let h = try await removedElsewhereUnread(newer: newer)
            let (contentID, hash) = newer ? (newerPolicyID, newerHash) : (policyID, PublisherHarness.hash)
            let (_, unlisted) = try await uploadedOnly(h)
            XCTAssertEqual(h.publishedContentIDs, [], "newer \(newer): the catalog that was read doesn't list it")
            XCTAssertEqual(h.published.links(sub: sub), [:])
            _ = try await h.publisher.liveCatalog()
            XCTAssertEqual(h.published.archives(sub: sub)[hash]?.state, .uploaded, "newer \(newer)")

            let entry = try await h.publisher.list(unlisted)
            XCTAssertEqual(entry.contentID, contentID)
            assertEqual(try await h.listed(), ["rec-other", contentID])
            XCTAssertEqual(h.published.links(sub: sub), [contentID: fileKey])
        }
    }

    /// The recording's file has another name since the first publish, so nothing kept under the name of now leads to the
    /// record of the archive that was removed.
    func testAnUploadUnderAnotherFileNameDropsTheRecordOfTheSameArchive() async throws {
        let h = try await removedElsewhereUnread(newer: false)
        await h.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        let outcome = await h.publish(fileName: "Launch.mov")
        let unlisted = try XCTUnwrap(outcome.atCommit, "\(outcome)").unlisted
        XCTAssertEqual(h.publishedContentIDs, [])
        XCTAssertEqual(h.published.links(sub: sub), [:])
        _ = try await h.publisher.liveCatalog()
        let entry = try await h.publisher.list(unlisted)
        XCTAssertEqual(entry.contentID, policyID)
        assertEqual(try await h.listed(), ["rec-other", policyID])
    }

    /// The same when the read ends inside the publish, whose save then meets another device's catalog.
    func testAReadInsideAPublishThatNoticesAnEarlierRemovalDoesNotEndIt() async throws {
        for newer in [false, true] {
            let h = try await removedElsewhereUnread(newer: newer)
            await h.stub.raceNextV2Put(seq: 50, envelope: try await CatalogFixtures.envelope(listing: ["rec-other", "rec-x"]))
            let outcome = await h.publish(onUploaded: { [publisher = h.publisher] _ in _ = try? await publisher.liveCatalog() })
            let contentID = newer ? newerPolicyID : policyID
            XCTAssertEqual(outcome.entry?.contentID, contentID, "newer \(newer): \(outcome)")
            assertEqual(try await h.listed(), ["rec-other", "rec-x", contentID])
        }
    }

    /// An entry the catalog lists keeps its record and link until the update that replaces it is saved.
    func testAnUploadKeepsWhatTheCatalogStillLists() async throws {
        let h = await harness()
        let first = await h.publish()
        XCTAssertNotNil(first.entry, "\(first)")
        let newer = await relaunched(h, newer: true)
        _ = try await uploadedOnly(newer)
        XCTAssertEqual(newer.publishedContentIDs, [policyID])
        XCTAssertEqual(newer.published.links(sub: sub), [policyID: fileKey])
    }

    /// What was written after the catalog was read isn't dropped by an upload either, though that catalog lacks it.
    func testAnUploadDropsNothingWrittenSinceTheCatalogWasRead() {
        let store = PublishedContentStore(storage: MemoryStorage(), key: TestKeys.published, linksKey: TestKeys.links,
                                          archivesKey: TestKeys.archives)
        store.record(sub: sub, contentID: "id-1", payloadHash: "h1", fileKey: "rec-1")
        store.link(sub: sub, contentID: "id-0", fileKey: "rec-1")
        store.link(sub: sub, contentID: "id-9", fileKey: "rec-9")
        let before = store.snapshot()
        store.record(sub: sub, contentID: "id-1", payloadHash: "h1", fileKey: "rec-1")
        store.noteUpload(sub: sub, payloadHash: "h2", contentID: "id-2", fileKey: "rec-1", base: ([], before))
        XCTAssertEqual(store.contentIDs(sub: sub), ["id-1"])
        XCTAssertEqual(store.links(sub: sub), ["id-1": "rec-1", "id-9": "rec-9"], "and another recording's stays")
    }

    /// An entry is linked again to the file it was linked to, while a catalog without it is read.
    func testALinkMadeWhileACatalogIsReadStays() async throws {
        let h = await harness()
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope(listing: ["rec-other"]))
        let account = sub
        h.publisher.linkPublished(sub: account, contentID: "rec-old", recordingFileName: PublisherHarness.fileName)
        _ = try await h.publisher.liveCatalog(onPointer: { [publisher = h.publisher] _ in
            publisher.linkPublished(sub: account, contentID: "rec-old", recordingFileName: PublisherHarness.fileName)
        })
        XCTAssertEqual(h.published.links(sub: sub), ["rec-old": fileKey])
        // One that was there before a read goes with it.
        _ = try await h.publisher.liveCatalog()
        XCTAssertEqual(h.published.links(sub: sub), [:])
    }

    // MARK: - What the value says

    /// The value is a file the app keeps. It says which archive to list, and nothing it says of other entries counts.
    func testAChangedValueDropsNoOtherEntry() async throws {
        let otherFile = CatalogContentID.fileKey(forRecordingFileName: "Recording 2.mov")
        let edits: [(String, (inout [String: Any]) -> Void)] = [
            ("entries to replace", { $0["replaced"] = ["rec-other", "rec-third"] }),
            ("another recording's file", { $0["recordingKey"] = otherFile }),
            ("no file", { $0["recordingKey"] = nil }),
        ]
        for (name, edit) in edits {
            let h = await harness()
            let entries = [
                try await CatalogFixtures.entry("rec-other", hash: CatalogFixtures.hashA),
                try await CatalogFixtures.entry("rec-third", hash: CatalogFixtures.hashB),
                try await CatalogFixtures.entry(fileKey, hash: CatalogFixtures.hashC),
            ]
            await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope(entries))
            h.published.record(sub: sub, contentID: "rec-other", payloadHash: CatalogFixtures.hashA, fileKey: otherFile)
            let (_, unlisted) = try await uploadedOnly(h)
            var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(unlisted)) as? [String: Any])
            XCTAssertNil(stored["replaced"])
            edit(&stored)
            let changed = try JSONDecoder().decode(UnlistedPublication.self, from: JSONSerialization.data(withJSONObject: stored))

            let entry = try await relaunched(h).publisher.list(changed)

            XCTAssertEqual(entry.replaced, [fileKey], "\(name): the recording's own earlier entry")
            assertEqual(try await h.listed(), ["rec-other", "rec-third", policyID], name)
            XCTAssertEqual(h.published.links(sub: sub), ["rec-other": otherFile, policyID: fileKey], name)
        }
    }

    /// An entry under another id than the archive's Policy ID would name no item.
    func testAValueWithAnotherPolicyIDIsRefused() async throws {
        for id in ["rec-a", newerPolicyID, policyID.uppercased(), ""] {
            let h = await harness()
            let (_, unlisted) = try await uploadedOnly(h)
            let changed = UnlistedPublication(policyID: id, payloadHash: unlisted.payloadHash, payloadSize: unlisted.payloadSize,
                                              title: unlisted.title, publishedAt: unlisted.publishedAt,
                                              recordingKey: unlisted.recordingKey, account: unlisted.account)
            let refused = await failure(id) { try await h.publisher.list(changed) }
            XCTAssertEqual(refused as? IrohPublishError, .invalidPolicyID, id)
            XCTAssertEqual(h.passkey.prompts.count, 1, id)
            assertEqual(try await h.listed(), nil, id)
        }
    }

    // MARK: - What this device knows

    /// The replaced entries are found when the listing is made: this device linked another one since the upload.
    func testALaterLinkCountsForAListingFinishedLater() async throws {
        let h = await harness()
        let linked = "rec-linked"
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry(linked, hash: CatalogFixtures.hashA),
        ]))
        let (failed, unlisted) = try await uploadedOnly(h)
        XCTAssertEqual(failed.publication.replacing, [fileKey])
        h.publisher.linkPublished(sub: sub, contentID: linked, recordingFileName: PublisherHarness.fileName)
        let entry = try await relaunched(h).publisher.list(unlisted)
        XCTAssertEqual(entry.replaced, [linked])
        assertEqual(try await h.listed(), [policyID])
    }

    /// The app's storage was lost: the archive is listed as a recording of its own.
    func testAnArchiveWithoutANoteReplacesNothing() async throws {
        let h = await harness()
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry(fileKey, hash: CatalogFixtures.hashA),
        ]))
        let (_, unlisted) = try await uploadedOnly(h)
        h.published.erase(sub: sub)
        XCTAssertEqual(h.published.archives(sub: sub), [:])
        let entry = try await h.publisher.list(unlisted)
        XCTAssertEqual(entry.replaced, [])
        assertEqual(try await h.listed(), [fileKey, policyID])
        XCTAssertEqual(h.published.links(sub: sub), [:])

        // Of a recording this device uploaded another archive of, it can't be the newest one.
        let other = await harness()
        let (failed, _) = try await uploadedOnly(other)
        other.published.erase(sub: sub)
        other.published.noteUpload(sub: sub, payloadHash: newerHash, contentID: newerPolicyID, fileKey: fileKey)
        let refused = await failure { try await other.publisher.list(failed.unlisted) }
        XCTAssertEqual(refused as? IrohPublishError, .newerArchiveUploaded)
    }

    /// The note is there before the app gets the value it keeps, so there is never one without the other.
    func testTheUploadIsNotedBeforeTheAppHearsOfIt() async throws {
        let h = await harness()
        let (published, account) = (h.published, sub)
        let noted = Slot<PublishedContentStore.Archive?>(nil)
        let outcome = await h.publish(onUploaded: { unlisted in
            noted.value = published.archives(sub: account)[unlisted.payloadHash]
        })
        XCTAssertNotNil(outcome.entry, "\(outcome)")
        XCTAssertEqual(noted.value, .init(state: .uploaded, contentID: policyID, fileKey: fileKey, change: noted.value?.change))
        XCTAssertEqual(h.published.archives(sub: sub)[PublisherHarness.hash]?.state, .listed)
    }

    // MARK: - The notes

    func testTheNotesFollowTheCatalog() {
        let defaults = ThrowawayDefaults.make(for: self)
        for storage in [UserDefaultsStorage(defaults), MemoryStorage()] as [any PublishingStorage] {
            let store = PublishedContentStore(storage: storage, key: TestKeys.published, linksKey: TestKeys.links,
                                              archivesKey: TestKeys.archives)
            func states() -> [String: PublishedContentStore.Archive.State] { store.archives(sub: sub).mapValues(\.state) }
            store.noteUpload(sub: sub, payloadHash: "h1", contentID: "id-1", fileKey: "rec-1")
            store.noteUpload(sub: sub, payloadHash: "h2", contentID: "id-2", fileKey: "rec-2")
            store.noteUpload(sub: sub, payloadHash: "h3", contentID: "id-3", fileKey: nil)
            store.noteUpload(sub: "other", payloadHash: "h1", contentID: "id-1", fileKey: "rec-1")
            XCTAssertEqual(states(), ["h1": .uploaded, "h2": .uploaded, "h3": .uploaded])
            store.record(sub: sub, contentID: "id-1", payloadHash: "h1", fileKey: "rec-1")
            store.noteUpload(sub: sub, payloadHash: "h4", contentID: "id-4", fileKey: "rec-1")
            XCTAssertEqual(states(), ["h1": .superseded, "h2": .uploaded, "h3": .uploaded, "h4": .uploaded])

            // The catalog lists an upload whose answer was lost, and an earlier archive's entry still.
            store.reconcile(sub: sub, listed: ["id-1", "id-2"], since: store.snapshot())
            XCTAssertEqual(states(), ["h1": .superseded, "h2": .listed, "h3": .uploaded, "h4": .uploaded])
            // The earlier entry went, and nothing of the recording is listed.
            store.reconcile(sub: sub, listed: ["id-2"], since: store.snapshot())
            XCTAssertEqual(states(), ["h1": .superseded, "h2": .listed, "h3": .uploaded, "h4": .removed])
            store.forgetAll(sub: sub)
            XCTAssertEqual(Set(states().values), [.removed])
            XCTAssertEqual(store.archives(sub: "other").mapValues(\.state), ["h1": .uploaded], "another account's are its own")
            store.erase(sub: sub)
            store.erase(sub: "other")
            XCTAssertEqual(storage.dictionary(forKey: TestKeys.archives).count, 0)
        }
        // What isn't a note is none.
        defaults.set([sub: ["h1": ["state": "none", "contentID": "id-1"], "h2": ["state": "listed"]]], forKey: TestKeys.archives)
        let store = PublishedContentStore(storage: .userDefaults(defaults), key: TestKeys.published, linksKey: TestKeys.links,
                                          archivesKey: TestKeys.archives)
        XCTAssertEqual(store.archives(sub: sub), [:])
    }

    /// The two steps of going on from a catalog that lists `listed`.
    private func giveUp(in store: PublishedContentStore, listed: Set<String>) {
        store.note(sub: sub, listed: listed, onceAccepted: "answer")
        store.settle(isAccepted: { $1 == "answer" })
    }

    /// What was listed is given up with the catalog that listed it. What was replaced or removed stays that.
    func testTheNotesOfWhatTheCreatorGaveUp() {
        let store = PublishedContentStore(storage: MemoryStorage(), key: TestKeys.published, linksKey: TestKeys.links,
                                          archivesKey: TestKeys.archives)
        func states() -> [String: PublishedContentStore.Archive.State] { store.archives(sub: sub).mapValues(\.state) }
        store.record(sub: sub, contentID: "id-1", payloadHash: "h1", fileKey: "rec-1")
        store.noteUpload(sub: sub, payloadHash: "h2", contentID: "id-2", fileKey: "rec-1")
        store.replace(sub: sub, contentID: "id-1")
        store.record(sub: sub, contentID: "id-2", payloadHash: "h2", fileKey: "rec-1")
        store.record(sub: sub, contentID: "id-3", payloadHash: "h3", fileKey: "rec-3")
        store.record(sub: sub, contentID: "id-4", payloadHash: "h4", fileKey: "rec-4")
        store.forget(sub: sub, contentID: "id-4")
        store.noteUpload(sub: sub, payloadHash: "h5", contentID: "id-5", fileKey: nil)
        store.record(sub: "other", contentID: "id-1", payloadHash: "h1", fileKey: "rec-1")
        XCTAssertEqual(states(), ["h1": .superseded, "h2": .listed, "h3": .listed, "h4": .removed, "h5": .uploaded])

        giveUp(in: store, listed: [])
        XCTAssertEqual(states(), ["h1": .superseded, "h2": .givenUp, "h3": .givenUp, "h4": .removed, "h5": .givenUp])
        XCTAssertEqual(store.contentIDs(sub: sub, ofFile: "rec-1"), ["id-1", "id-2"])
        XCTAssertEqual(store.archives(sub: "other").mapValues(\.state), ["h1": .listed])

        // The catalog the creator goes on from lists one of the two.
        store.reconcile(sub: sub, listed: ["id-1", "id-3"], since: store.snapshot())
        XCTAssertEqual(states(), ["h1": .superseded, "h2": .uploaded, "h3": .listed, "h4": .removed, "h5": .uploaded])
        XCTAssertEqual(store.contentIDs(sub: sub), ["id-3"])
        // From here on it is as ever: what was listed and isn't was removed.
        store.reconcile(sub: sub, listed: [], since: store.snapshot())
        XCTAssertEqual(states(), ["h1": .superseded, "h2": .uploaded, "h3": .removed, "h4": .removed, "h5": .uploaded])
    }

    /// What is done here while a catalog is read ends as it began, for each kind of change: the read says nothing about it.
    func testAReadSaysNothingAboutWhatChangedToWhatItWas() {
        let changes: [(String, PublishedContentStore.Archive.State, (PublishedContentStore, String) -> Void)] = [
            ("listed", .listed, { $0.record(sub: $1, contentID: "id-1", payloadHash: "h1", fileKey: "rec-1") }),
            ("listed, with no file given", .listed, { $0.record(sub: $1, contentID: "id-1", payloadHash: "h1") }),
            ("removed", .removed, { $0.forget(sub: $1, contentID: "id-1") }),
            ("emptied", .removed, { $0.forgetAll(sub: $1) }),
            ("uploaded", .uploaded, {
                $0.noteUpload(sub: $1, payloadHash: "h1", contentID: "id-1", fileKey: "rec-1")
            }),
        ]
        for (name, state, change) in changes {
            let store = PublishedContentStore(storage: MemoryStorage(), key: TestKeys.published, linksKey: TestKeys.links,
                                              archivesKey: TestKeys.archives)
            store.record(sub: sub, contentID: "id-1", payloadHash: "h1", fileKey: "rec-1")
            change(store, sub)
            func kept() -> [AnyHashable] { [store.contentIDs(sub: sub), store.links(sub: sub), store.archives(sub: sub)["h1"]?.state] }
            let (before, snapshot) = (kept(), store.snapshot())
            change(store, sub)
            XCTAssertEqual(kept(), before, name)
            // It says the opposite of what was done.
            store.reconcile(sub: sub, listed: state == .removed ? ["id-1"] : [], since: snapshot)
            XCTAssertEqual(kept(), before, name)
            XCTAssertEqual(store.archives(sub: sub)["h1"]?.state, state, name)
        }
    }

    /// The creator goes on from no catalog, protects the recording again and uploads that: the missing earlier entry isn't a
    /// removal of the later archive.
    func testWhatWasGivenUpSaysNothingAboutTheNextUpload() {
        let store = PublishedContentStore(storage: MemoryStorage(), key: TestKeys.published, linksKey: TestKeys.links,
                                          archivesKey: TestKeys.archives)
        func states() -> [String: PublishedContentStore.Archive.State] { store.archives(sub: sub).mapValues(\.state) }
        store.record(sub: sub, contentID: "id-1", payloadHash: "h1", fileKey: "rec-1")
        store.record(sub: sub, contentID: "id-9", payloadHash: "h9", fileKey: "rec-9")
        giveUp(in: store, listed: [])
        store.noteUpload(sub: sub, payloadHash: "h2", contentID: "id-2", fileKey: "rec-1")
        store.noteUpload(sub: sub, payloadHash: "h3", contentID: "id-3", fileKey: "rec-3")
        XCTAssertEqual(states(), ["h1": .superseded, "h2": .givenUp, "h3": .uploaded, "h9": .givenUp])
        store.reconcile(sub: sub, listed: [], since: store.snapshot())
        XCTAssertEqual(states(), ["h1": .superseded, "h2": .uploaded, "h3": .uploaded, "h9": .uploaded])

        // With nothing given up, the earlier entry's removal is the recording's.
        store.record(sub: sub, contentID: "id-9", payloadHash: "h9", fileKey: "rec-9")
        store.noteUpload(sub: sub, payloadHash: "h8", contentID: "id-8", fileKey: "rec-9")
        store.reconcile(sub: sub, listed: [], since: store.snapshot())
        XCTAssertEqual(states()["h8"], .removed)
    }

    /// Two publishes at a time each keep their note.
    func testNotesOfTwoPublishesAtATimeAreBothKept() async {
        let store = PublishedContentStore(storage: MemoryStorage(), key: TestKeys.published, linksKey: TestKeys.links,
                                          archivesKey: TestKeys.archives)
        let account = sub
        await withTaskGroup { group in
            for number in 0..<200 {
                group.addTask {
                    store.noteUpload(sub: account, payloadHash: "h\(number)", contentID: "id-\(number)", fileKey: "rec-\(number)")
                }
            }
        }
        XCTAssertEqual(store.archives(sub: account).count, 200)
    }
}

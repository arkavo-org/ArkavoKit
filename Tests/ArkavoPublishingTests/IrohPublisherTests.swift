import ArkavoCatalog
import CryptoKit
import XCTest
@testable import ArkavoPublishing

/// A publish step by step: the checks before any request, the session, the push, ingest and the owner record, what
/// each refusal of the node becomes, and the account a removal, a clear and a record belong to.
@MainActor
final class IrohPublisherTests: XCTestCase {
    private typealias FakeNode = PublisherHarness.FakeNode
    private typealias Slot = PublisherHarness.Slot

    private let sub = TestTokens.sub
    /// A second account signed in on the same device.
    private let otherSub = TestTokens.owner
    private let archiveHash = PublisherHarness.hash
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

    private func assertPublish(_ h: PublisherHarness, throws expected: IrohPublishError, _ reason: String = "",
                               file: StaticString = #filePath, line: UInt = #line) async {
        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, expected, "\(reason) \(outcome)", file: file, line: line)
    }

    private func token(entitlements: [String]?) -> String {
        TestTokens.token(sub: sub, exp: PublisherHarness.expiry, entitlements: entitlements)
    }

    // MARK: - The session and the device token

    func testTheOwnershipReadsThePublishSessionAndTheCatalogPutCarryTheDeviceToken() async throws {
        // The node's publishing decision refuses a request that names no device.
        let h = await harness { await $0.requireDeviceToken() }
        await h.stub.setOwners(["none", "none", "you"], payloadHash: archiveHash)
        // Each ask gives another token, so each request shows which ask it came from.
        h.countDeviceTokens()

        _ = try await published(h)

        let requests = await h.stub.requests
        XCTAssertEqual(requests.map { "\($0.line) \($0.headers["X-Entity-Token"] ?? "-")" }, [
            "GET /node -",
            "\(catalogRead) -",
            // The first ask, after the prompt: the ownership read and the session.
            "\(ownerRead) device-token-1",
            "POST /publish/sessions device-token-1",
            "\(ingestPoll) -",
            // The second, once for the whole wait.
            "\(ownerRead) device-token-2",
            "\(ownerRead) device-token-2",
            "\(catalogRead) -",
            // The catalog service's own.
            "\(catalogPut) device-token-3",
        ])
        let token = PublisherHarness.validToken
        for request in requests where request.headers["X-Entity-Token"] != nil {
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(token)", request.line)
        }
        XCTAssertEqual(h.deviceToken.calls, [token, token, token], "each ask is for the token the request sends")
    }

    func testTheSessionIsSignedAfterTheDeviceTokenMint() async throws {
        let h = await harness()
        // A first-time mint takes this long.
        let clock = h.clock
        h.deviceToken.onCall { _ in clock.advance(15) }

        _ = try await published(h)

        let afterMint = Int64(PublisherHarness.now.timeIntervalSince1970) + 15
        let requests = await h.stub.requests
        let session = try XCTUnwrap(requests.first { $0.path == "/publish/sessions" })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(session.body)) as? [String: Any])
        XCTAssertEqual(body["timestamp"] as? Int64, afterMint, "the timestamp is taken after the mint")
        let signed = await h.node.signed
        let message = String(decoding: try XCTUnwrap(signed.first), as: UTF8.self)
        XCTAssertTrue(message.hasSuffix("\n\(afterMint)"), "and so is the signed message")
        XCTAssertEqual(session.headers["X-Entity-Token"], "device-token-1")
    }

    func testAPublishWithoutADeviceTokenSendsNoHeader() async throws {
        let h = await harness()
        h.deviceToken.token = nil

        _ = try await published(h)

        let requests = await h.stub.requests
        XCTAssertTrue(requests.contains { $0.line == "POST /publish/sessions" })
        XCTAssertTrue(requests.contains { $0.line == catalogPut })
        for request in requests {
            XCTAssertNil(request.headers["X-Entity-Token"], request.line)
        }
        XCTAssertEqual(h.deviceToken.calls.count, 3, "the upload, the owner wait, the catalog update")
    }

    func testANodeThatNeedsADeviceRefusesAPublishWithoutOneAtTheSessionBeforeAnyPush() async throws {
        let h = await harness { await $0.requireDeviceToken() }
        h.deviceToken.token = nil

        // The ownership read's 403 is the decision the session meets next: the publish goes on to the session.
        await assertPublish(h, throws: .notAccepted)

        assertEqual(await h.lines(), ["GET /node", catalogRead, ownerRead, "POST /publish/sessions"])
        assertEqual(await h.pushes(), 0, "nothing pushed")
        XCTAssertEqual(IrohPublishError.from(status: 403, message: "publishing not permitted"), .notAccepted)
    }

    func testPublishRunsNodeSessionPushIngestThenCatalog() async throws {
        let h = await harness { await $0.requireDeviceToken() }

        let publication = try await published(h).publication

        assertEqual(await h.lines(), [
            "GET /node",
            // The prepare reads the catalog (none yet) and signs before the upload.
            catalogRead,
            // Whose the node says the archive is, after the prompt and before the session: nobody's yet.
            ownerRead,
            "POST /publish/sessions",
            ingestPoll,
            // The node's last write of the ingest: this account owns it now.
            ownerRead,
            catalogRead,
            catalogPut,
        ])
        // The ownership reads carry the bearer token and the device token, and are never the URL cache's answer.
        let token = PublisherHarness.validToken
        let ownerReads = await h.ownerReads()
        XCTAssertEqual(ownerReads.count, 2)
        for read in ownerReads {
            XCTAssertEqual(read.headers["Authorization"], "Bearer \(token)")
            XCTAssertEqual(read.headers["X-Entity-Token"], "device-token-1")
            XCTAssertEqual(read.timeoutInterval, 10, "a read that gets no data counts as no answer after ten seconds")
            XCTAssertEqual(read.cachePolicy, .reloadIgnoringLocalCacheData)
        }
        XCTAssertEqual(h.clock.sleeps, [], "the blob and its owner were there at the first ask")

        // The session proves possession of the endpoint key, bound to this token. `GoldenTests` checks the whole message.
        let signed = await h.node.signed
        XCTAssertEqual(signed.count, 1)
        let message = try XCTUnwrap(signed.first)
        XCTAssertTrue(String(decoding: message, as: UTF8.self).hasSuffix(
            " publish-session v1\n\(FakeNode.endpoint)\n\(CatalogStub.hash(Data(token.utf8)))\n1792371723"))
        let requests = await h.stub.requests
        let session = try XCTUnwrap(requests.first { $0.path == "/publish/sessions" })
        XCTAssertEqual(session.headers["Authorization"], "Bearer \(token)")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(session.body)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["endpointId", "timestamp", "signature"])
        XCTAssertEqual(body["endpointId"] as? String, FakeNode.endpoint)
        XCTAssertEqual(body["timestamp"] as? Int, 1_792_371_723)
        XCTAssertEqual(body["signature"] as? String,
                       SHA512.hash(data: message).map { String(format: "%02x", $0) }.joined())

        // The archive goes to the endpoint GET /node named.
        let pushes = await h.node.pushes
        XCTAssertEqual(pushes.map(\.file), [PublisherHarness.archive])
        XCTAssertEqual(pushes.map(\.address), [
            IrohNodeAddress(endpointId: CatalogStub.nodeEndpoint, relayUrl: "https://relay.example/",
                            directAddresses: ["203.0.113.5:11204"], maxBlobBytes: nil),
        ])

        // The item is the TDF: the contentID is the manifest's Policy ID, not the file's name.
        XCTAssertEqual(publication.contentID, CatalogFixtures.policyID)
        XCTAssertEqual(publication.contentID, CatalogContentID.policyUUID(ofManifestJSON: CatalogFixtures.recordingManifest))
        let fileKey = CatalogContentID.fileKey(forRecordingFileName: PublisherHarness.fileName)
        XCTAssertEqual(publication.replacing, [fileKey], "the entry of the file's earlier archive, were one listed")
        XCTAssertEqual(publication.recordingKey, fileKey)
        XCTAssertEqual(publication.payloadHash, archiveHash)
        XCTAssertEqual(publication.payloadSize, UInt64(PublisherHarness.size))
        let catalog = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(catalog.entries.map(\.contentID), [publication.contentID])
        let entry = try XCTUnwrap(catalog.entries.first)
        XCTAssertEqual(entry.version, 1)
        assertEqual(try await CatalogFixtures.metadata(of: entry).title, "Studio session")
        XCTAssertTrue(h.isPublished(publication.contentID))
        XCTAssertEqual(h.defaults.dictionary(forKey: TestKeys.published) as? [String: [String: String]],
                       [sub: [publication.contentID: archiveHash]])
        XCTAssertEqual(h.defaults.dictionary(forKey: TestKeys.links) as? [String: [String: String]],
                       [sub: [publication.contentID: fileKey]], "linked to the recording's file")
        XCTAssertEqual(h.publisher.publishedLinks(sub: sub), [publication.contentID: fileKey])
        XCTAssertEqual(h.publisher.publishedLinks(sub: otherSub), [:])
    }

    func testSessionAnswering200ContinuesThePublish() async throws {
        let h = await harness { await $0.setSession(200) }
        _ = try await published(h)
        assertEqual(await h.lines(), ["GET /node", catalogRead, ownerRead, "POST /publish/sessions", ingestPoll, ownerRead,
                                      catalogRead, catalogPut])
    }

    func testANodeWithoutPublishSessionsStillPublishes() async throws {
        let h = await harness { await $0.setSession(404, error: "no route") }
        _ = try await published(h)
        // A node without publish sessions records no owners, so it answers `none` for ever. Its 404 to the session says
        // so, and the publish doesn't wait for an owner: the one ownership read is the one before the session.
        assertEqual(await h.lines(), ["GET /node", catalogRead, ownerRead, "POST /publish/sessions", ingestPoll,
                                      catalogRead, catalogPut])
        XCTAssertEqual(h.clock.sleeps, [])
        XCTAssertEqual(h.deviceToken.calls.count, 2, "the upload and the catalog update; no wait, so no ask for one")
    }

    // MARK: - Policy IDs

    func testPublishRefusesAnArchiveWithoutAPolicyIDBeforeAnyRequest() async throws {
        let fileKeyShaped = CatalogFixtures.recordingManifest(
            attributes: [CatalogFixtures.campaignFQN], policyID: "rec-0123456789abcdef0123456789abcdef")
        let notAUUID = CatalogFixtures.recordingManifest(attributes: [CatalogFixtures.campaignFQN], policyID: "recording-1")
        for (reason, manifest) in [("36 bytes, but no UUID", fileKeyShaped), ("no UUID", notAUUID)] {
            let h = await harness()
            h.archiveManifest.value = .success(manifest)

            await assertPublish(h, throws: .invalidPolicyID, reason)

            assertEqual(await h.lines(), [], "\(reason): no request, not even GET /node")
            let signed = await h.node.signed.count
            XCTAssertEqual(signed, 0, "\(reason): no session signature")
            assertEqual(await h.pushes(), 0, "\(reason): nothing pushed")
            XCTAssertTrue(h.publishedContentIDs.isEmpty, reason)
        }
    }

    func testAnArchiveWhoseManifestUUIDIsUppercasePublishesUnderTheLowercaseContentID() async throws {
        // Another writer's archive: its manifest carries the policy uuid in uppercase. A reader lowercases it at once.
        let policyID = CatalogFixtures.policyID
        let h = await harness()
        await h.stub.setRecordingPolicyID(policyID.uppercased(), payloadHash: archiveHash)
        h.archiveManifest.value = .success(CatalogFixtures.recordingManifest(
            attributes: [CatalogFixtures.campaignFQN], policyID: policyID.uppercased()))

        let entry = try await published(h)

        XCTAssertEqual(entry.publication.contentID, policyID, "lowercase, as every writer lists it")
        XCTAssertEqual(entry.contentID, policyID)
        assertEqual(try await h.listed(), [policyID], "the node, which compares the manifest's uuid in lowercase, took it")
        XCTAssertEqual(h.defaults.dictionary(forKey: TestKeys.published) as? [String: [String: String]],
                       [sub: [policyID: archiveHash]])
    }

    // MARK: - The published-content record

    func testLinksAreKeptPerAccountAndForgottenWithTheirRecords() {
        let defaults = ThrowawayDefaults.make(for: self)
        let store = PublishedContentStore(storage: .userDefaults(defaults), key: TestKeys.published, linksKey: TestKeys.links,
                                          archivesKey: TestKeys.archives)
        // A value that isn't a [contentID: file-name id] dictionary is ignored.
        defaults.set(["id-a": "rec-1"], forKey: TestKeys.links)
        XCTAssertEqual(store.links(sub: sub), [:])

        store.record(sub: sub, contentID: "id-a", payloadHash: CatalogFixtures.recordedHashA, fileKey: "rec-1")
        store.record(sub: sub, contentID: "id-b", payloadHash: CatalogFixtures.recordedHashB, fileKey: "rec-2")
        store.record(sub: sub, contentID: "id-c", payloadHash: CatalogFixtures.recordedHashA)
        store.link(sub: sub, contentID: "id-d", fileKey: "rec-1")
        store.record(sub: otherSub, contentID: "id-a", payloadHash: CatalogFixtures.recordedHashA, fileKey: "rec-9")
        XCTAssertEqual(store.links(sub: sub), ["id-a": "rec-1", "id-b": "rec-2", "id-d": "rec-1"],
                       "a record without a file has no link, and a link needs no record")
        XCTAssertEqual(store.contentIDs(sub: sub), ["id-a", "id-b", "id-c"])
        XCTAssertEqual(store.links(sub: otherSub), ["id-a": "rec-9"])
        XCTAssertEqual(CatalogContentID.recorded(forFileName: "x", in: store.links(sub: sub)), [])

        // A removal forgets the record and the link.
        store.forget(sub: sub, contentID: "id-a")
        XCTAssertEqual(store.links(sub: sub), ["id-b": "rec-2", "id-d": "rec-1"])
        XCTAssertEqual(store.contentIDs(sub: sub), ["id-b", "id-c"])
        XCTAssertEqual(store.links(sub: otherSub), ["id-a": "rec-9"], "another account's are left alone")

        // A reconcile forgets what the catalog doesn't list.
        store.reconcile(sub: sub, listed: ["id-b", "id-c"], since: store.snapshot())
        XCTAssertEqual(store.links(sub: sub), ["id-b": "rec-2"])
        XCTAssertEqual(store.contentIDs(sub: sub), ["id-b", "id-c"])
        store.reconcile(sub: sub, listed: [], since: store.snapshot())
        XCTAssertEqual(store.links(sub: sub), [:])
        XCTAssertEqual(defaults.dictionary(forKey: TestKeys.links) as? [String: [String: String]],
                       [otherSub: ["id-a": "rec-9"]], "an account with no link left has no key")

        // An account deletion forgets everything of the account.
        store.forgetAll(sub: otherSub)
        XCTAssertEqual(store.links(sub: otherSub), [:])
        XCTAssertTrue(store.contentIDs(sub: otherSub).isEmpty)
    }

    func testPublishedRecordBelongsToTheAccountThatPublished() async throws {
        let contentID = CatalogFixtures.policyID
        let a = await harness()
        // A value that isn't a [contentID: payloadHash] dictionary is ignored.
        a.defaults.set([contentID: CatalogFixtures.recordedHashA], forKey: TestKeys.published)
        XCTAssertFalse(a.isPublished(contentID))
        XCTAssertEqual(a.publishedContentIDs, [])
        _ = try await published(a)
        XCTAssertTrue(a.isPublished(contentID))
        XCTAssertEqual(a.publishedContentIDs, [contentID])
        XCTAssertEqual(a.defaults.dictionary(forKey: TestKeys.published) as? [String: [String: String]],
                       [sub: [contentID: archiveHash]])

        // Another account on this device, over the same UserDefaults, doesn't see the first one's record.
        let b = PublisherHarness(for: self, sub: otherSub, defaults: a.defaults)
        XCTAssertFalse(b.isPublished(contentID))
        XCTAssertEqual(b.publishedContentIDs, [])

        // Signed out: no record is visible, and a removal fails before any request.
        a.session.value = nil
        XCTAssertFalse(a.isPublished(contentID))
        XCTAssertEqual(a.publishedContentIDs, [])
        let requests = await a.lines().count
        do {
            try await a.publisher.remove(contentID: contentID)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? IrohPublishError, .notSignedIn)
        }
        assertEqual(await a.lines(after: requests), [])

        // Signed in as the other account on the same publisher: still not its record.
        a.session.value = TestTokens.token(sub: otherSub, exp: PublisherHarness.expiry)
        XCTAssertFalse(a.isPublished(contentID))
        XCTAssertEqual(a.publishedContentIDs, [])

        // Back as the first account, the record is there again.
        a.session.value = PublisherHarness.validToken
        XCTAssertTrue(a.isPublished(contentID))
        XCTAssertEqual(a.publishedContentIDs, [contentID])
    }

    func testRemovalForgetsOnlyTheSignedInAccountsRecord() async throws {
        let a = await harness()
        let b = PublisherHarness(for: self, sub: otherSub, defaults: a.defaults)
        await b.stub.setBlobSizes([PublisherHarness.size])

        // Both accounts publish the same recording file, so the contentID is shared.
        let contentID = try await published(a).contentID
        assertEqual(try await published(b).contentID, contentID)

        // A removal is for the account it was begun for, whoever is signed in by then.
        let (requests, prompts) = (await b.lines().count, b.passkey.prompts.count)
        do {
            try await b.publisher.remove(contentID: contentID, for: sub)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? IrohPublishError, .notSignedIn)
        }
        assertEqual(await b.lines(after: requests), [])
        XCTAssertEqual(b.passkey.prompts.count, prompts)
        XCTAssertTrue(b.isPublished(contentID))

        try await b.publisher.remove(contentID: contentID, for: otherSub)
        XCTAssertFalse(b.isPublished(contentID))
        XCTAssertTrue(a.isPublished(contentID))
        XCTAssertEqual(a.defaults.dictionary(forKey: TestKeys.published) as? [String: [String: String]],
                       [sub: [contentID: archiveHash]])
        assertEqual(try await a.listed(), [contentID], "the first account's catalog keeps the entry")
        assertEqual(try await b.listed(), [], "the other's is read with its own owner")
    }

    // MARK: - The owner record after a push

    func testTheCatalogWaitsForTheNodeToRecordTheOwnerAfterAPush() async throws {
        let h = await harness()
        // The blob is served at once, and the owner record, the node's last write, comes two asks later. The stub's
        // `PUT` refuses a recording nobody owns, so a catalog sent early would fail this publish.
        await h.stub.setOwners(["none", "none", "none", "you"], payloadHash: archiveHash)

        let entry = try await published(h)

        assertEqual(await h.lines(), ["GET /node", catalogRead, ownerRead, "POST /publish/sessions", ingestPoll,
                                      ownerRead, ownerRead, ownerRead, catalogRead, catalogPut])
        XCTAssertEqual(h.clock.sleeps, [2, 2], "two seconds between reads")
        XCTAssertTrue(h.isPublished(entry.contentID))
    }

    func testAnOwnerTheNodeNeverRecordsEndsTheWaitAndTheNodeAsksForThePushAgain() async throws {
        let h = await harness()
        // The node answers `none` for as long as it is asked.
        await h.stub.setOwners(["none"], payloadHash: archiveHash)

        let outcome = await h.publish()

        // The wait is bounded, and then the node decides: its 422 names the entry, so the archive is pushed again.
        let failure = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        XCTAssertEqual(failure.error, .recordingHasNoOwner)
        XCTAssertTrue(failure.error.asksForUpload)
        XCTAssertNotNil(failure.prepared, "the signed update is kept for after the push")
        // A read every two seconds from the ingest's confirmation, the last one thirty seconds after it.
        XCTAssertEqual(h.clock.sleeps, Array(repeating: 2, count: 15))
        XCTAssertEqual(h.clock.sleeps.reduce(0, +), IrohPublisher.ownerTimeout)
        XCTAssertEqual(IrohPublisher.ownerTimeout, 30)
        XCTAssertEqual(IrohPublisher.ownerPollDelay, 2)
        assertEqual(await h.ownerReads().count, 17, "one before the session, sixteen after the push")
        assertEqual(await h.puts().count, 1)
        XCTAssertFalse(h.isPublished(CatalogFixtures.policyID), "nothing recorded as published")
    }

    func testTheOwnerWaitKeepsAskingThroughReadsThatFail() async throws {
        let h = await harness()
        // After the push: a 503, a request that never arrives, a 502, no owner yet, then the owner. None of the
        // failures ends the wait.
        await h.stub.setOwners(["none", "503", "drop", "502", "none", "you"], payloadHash: archiveHash)

        let entry = try await published(h)

        XCTAssertEqual(h.clock.sleeps, [2, 2, 2, 2])
        assertEqual(await h.ownerReads().count, 6)
        XCTAssertTrue(h.isPublished(entry.contentID))
    }

    func testTheOwnerWaitEndsAtOnceWhenTheNodeRefusesTheRead() async throws {
        for (status, message) in [(401, "invalid token"), (403, "publishing not permitted")] {
            let h = await harness()
            // The second ask for a device token comes right before the wait: from then on the node refuses the read.
            let (stub, probe) = (h.stub, h.deviceToken)
            probe.onCall { [unowned probe] _ in
                if probe.calls.count == 2 { await stub.setOwnerRead(status: status, error: message) }
            }

            // The next read would meet the same refusal, so nothing is waited for; the catalog update decides.
            let entry = try await published(h, "\(status)")

            XCTAssertEqual(h.clock.sleeps, [], "\(status)")
            assertEqual(await h.ownerReads().count, 2, "\(status): the check, then one read")
            assertEqual(await h.puts().count, 1, "\(status)")
            XCTAssertTrue(h.isPublished(entry.contentID), "\(status)")
        }
    }

    func testTheOwnerWaitCountsTheTimeItsReadsTake() async throws {
        let h = await harness()
        await h.stub.setOwners(["none"], payloadHash: archiveHash)
        // Each ownership read takes ten seconds to answer.
        let clock = h.clock
        h.wire.before { request in
            if request.url?.path.hasPrefix("/publish/recordings/") == true { clock.advance(10) }
        }

        let outcome = await h.publish()

        XCTAssertEqual(outcome.atCommit?.error, .recordingHasNoOwner, "\(outcome)")
        // Reads are sent 0, 12, 24 and 36 seconds into the wait: the fourth is the first at or past the bound, and
        // the last.
        XCTAssertEqual(h.clock.sleeps, [2, 2, 2])
        assertEqual(await h.ownerReads().count, 5, "the check, then four")
    }

    func testAPushTheNodeRefusesIsExplainedByWhoOwnsTheRecording() async throws {
        // An iroh refusal carries no reason. Another account claimed the archive after the first ownership read.
        let h = await harness { await $0.requireDeviceToken() }
        await h.stub.setOwners(["none", "another account"], payloadHash: archiveHash)
        await h.node.setPushResult(.failure(URLError(.networkConnectionLost)))
        h.countDeviceTokens()
        await assertPublish(h, throws: .recordingBelongsToAnotherAccount(title: "Studio session"))
        assertEqual(await h.puts().count, 0)
        // The read after the failed push carries a device token asked for then.
        let reads = await h.ownerReads()
        XCTAssertEqual(reads.map { $0.headers["X-Entity-Token"] }, ["device-token-1", "device-token-2"])

        // The same when the push seems to succeed and the node never ingests it.
        let silent = await harness { await $0.setBlobSizes([nil]) }
        await silent.stub.setOwners(["none", "another account"], payloadHash: archiveHash)
        await assertPublish(silent, throws: .recordingBelongsToAnotherAccount(title: "Studio session"))

        // Any other answer leaves the failure as it was.
        for answers in [["none"], ["none", "you"]] {
            let other = await harness()
            await other.stub.setOwners(answers, payloadHash: archiveHash)
            await other.node.setPushResult(.failure(URLError(.networkConnectionLost)))
            await assertPublish(other, throws: .notAccepted, "\(answers)")
        }
        let unanswered = await harness { await $0.setOwnerRead(status: 404, error: "no route") }
        await unanswered.node.setPushResult(.failure(URLError(.networkConnectionLost)))
        await assertPublish(unanswered, throws: .notAccepted)
        assertEqual(await unanswered.puts().count, 0)
    }

    // MARK: - Publishing denials

    /// The `reason` values a `publishing not permitted` body may carry, as JSON text, and the failure each is. No
    /// reason, an unknown code and a reason that is not a string all read as a plain denial.
    private static let denials: [(reason: String?, expected: IrohPublishError)] = [
        (#""device""#, .deviceNotVerified), (#""creator_membership""#, .entitlementRequired),
        (#""denied""#, .notAccepted), (nil, .notAccepted), (#""tier""#, .notAccepted), ("7", .notAccepted),
    ]

    func testAPublishingDenialAtTheSessionReadsByItsReason() async throws {
        for (reason, expected) in Self.denials {
            // The ownership read is denied the same way, and never decides: the session does.
            let h = await harness { await $0.denyPublishing(on: [.ownershipRead, .session], reason: reason) }

            await assertPublish(h, throws: expected, "\(reason ?? "no reason")")

            assertEqual(await h.lines(), ["GET /node", catalogRead, ownerRead, "POST /publish/sessions"],
                        "\(reason ?? "no reason")")
            assertEqual(await h.pushes(), 0, "\(reason ?? "no reason"): nothing pushed")
        }
        XCTAssertEqual(IrohPublishError.notPermitted(.creatorMembership),
                       IrohPublishError.from(status: 403, message: "publishing entitlement required"),
                       "the membership reads as the entitlement refusal does")
    }

    func testTheSessionsAnswerCountsAndNotTheOwnershipReads() async throws {
        for (reason, _) in Self.denials {
            let h = await harness { await $0.denyPublishing(on: [.ownershipRead], reason: reason) }

            // Whatever reason the read's 403 gives, the session's answer decides; the wait ends at its first read.
            let entry = try await published(h, "\(reason ?? "no reason")")

            XCTAssertTrue(h.isPublished(entry.contentID), "\(reason ?? "no reason")")
            assertEqual(await h.ownerReads().count, 2, "\(reason ?? "no reason")")
            XCTAssertEqual(h.clock.sleeps, [], "\(reason ?? "no reason")")
        }
    }

    func testAPublishingDenialOfTheCatalogUpdateReadsByItsReason() async throws {
        for (reason, expected) in Self.denials {
            let h = await harness { await $0.denyPublishing(on: [.catalogPut], reason: reason) }
            let outcome = await h.publish()
            let failure = try XCTUnwrap(outcome.atCommit, "\(reason ?? "no reason"): \(outcome)")
            XCTAssertEqual(failure.error, expected, "\(reason ?? "no reason")")
            XCTAssertNotNil(failure.prepared, "\(reason ?? "no reason"): the signed update is kept")
            assertEqual(await h.pushes(), 1, "\(reason ?? "no reason"): the push had succeeded")

            // The same refusal of a removal's catalog.
            let removing = await harness()
            let contentID = try await published(removing).contentID
            await removing.stub.denyPublishing(on: [.catalogPut], reason: reason)
            do {
                try await removing.publisher.remove(contentID: contentID)
                XCTFail("\(reason ?? "no reason"): the node refuses the catalog")
            } catch {
                XCTAssertEqual(error as? IrohPublishError, expected, "\(reason ?? "no reason")")
            }
            XCTAssertTrue(removing.isPublished(contentID),
                          "\(reason ?? "no reason"): the record is kept")
        }
    }

    // MARK: - Ingest

    func testIngestIsPolledWithBackoffUntilTheSizeMatches() async throws {
        let h = await harness { await $0.setBlobSizes([nil, nil, 99, nil, PublisherHarness.size]) }
        _ = try await published(h)
        XCTAssertEqual(h.clock.sleeps, [1, 2, 3, 5])
    }

    /// The error of a publish whose archive the node didn't confirm, with what finishes it later.
    private func assertUnconfirmed(_ h: PublisherHarness, _ reason: String = "", file: StaticString = #filePath,
                                   line: UInt = #line) async throws {
        let outcome = await h.publish()
        let failure = try XCTUnwrap(outcome.atCommit, "\(reason) \(outcome)", file: file, line: line)
        XCTAssertEqual(failure.error, .ingestUnconfirmed, reason, file: file, line: line)
        XCTAssertNotEqual(failure.error, .notAccepted, "a refusal is another error", file: file, line: line)
        XCTAssertNotNil(failure.prepared, "\(reason): the signed update is kept", file: file, line: line)
        XCTAssertEqual(failure.unlisted.payloadHash, archiveHash, reason, file: file, line: line)
        XCTAssertEqual(failure.unlisted.account, sub, reason, file: file, line: line)
    }

    func testIngestIsWaitedForTwentyMinutesByDefault() async throws {
        XCTAssertEqual(IrohPublisher.defaultIngestTimeout, 1_200)
        let h = await harness { await $0.setBlobSizes([nil]) }
        try await assertUnconfirmed(h)
        XCTAssertEqual(h.clock.sleeps.prefix(7), [1, 2, 3, 5, 10, 15, 15])
        XCTAssertEqual(h.clock.sleeps.reduce(0, +), 1_200, "the last ask is when the time is up")
        assertEqual(await h.lines().filter { $0 == ingestPoll }.count, h.clock.sleeps.count + 1)
        assertEqual(await h.pushes(), 1)
        assertEqual(await h.puts().count, 0, "nothing is listed")
    }

    func testTheAppSaysHowLongIngestIsWaitedFor() async throws {
        for (timeout, sleeps) in [(0, []), (1, [1]), (5, [1, 2, 2]), (30, [1, 2, 3, 5, 10, 9])] as [(TimeInterval, [TimeInterval])] {
            let h = PublisherHarness(for: self, ingestTimeout: timeout)
            await h.stub.setBlobSizes([nil])
            try await assertUnconfirmed(h, "\(timeout)")
            XCTAssertEqual(h.clock.sleeps, sleeps, "\(timeout)")
        }
        // Confirmed at the last ask.
        let h = PublisherHarness(for: self, ingestTimeout: 5)
        await h.stub.setBlobSizes([nil, nil, nil, PublisherHarness.size])
        _ = try await published(h)
        XCTAssertEqual(h.clock.sleeps, [1, 2, 2])
    }

    func testTheIngestWaitCountsTheTimeItsReadsTakeAndEndsWithAClockThatStands() async throws {
        let slow = PublisherHarness(for: self, ingestTimeout: 30)
        await slow.stub.setBlobSizes([nil])
        let (clock, poll) = (slow.clock, "/blobs/\(archiveHash)")
        slow.wire.before { if $0.url?.path == poll { clock.advance(10) } }
        try await assertUnconfirmed(slow, "slow reads")
        XCTAssertEqual(slow.clock.sleeps, [1, 2])

        let back = PublisherHarness(for: self, ingestTimeout: 5)
        await back.stub.setBlobSizes([nil])
        let standing = back.clock
        standing.onSleep { standing.advance(-15) }
        try await assertUnconfirmed(back, "a clock set back")
        XCTAssertEqual(back.clock.sleeps, [1, 2, 2])
    }

    func testAPublishCancelledInTheIngestWaitEndsAtOnce() async throws {
        let h = await harness { await $0.setBlobSizes([nil]) }
        let running = PublisherHarness.Slot<(@Sendable () -> Void)?>(nil)
        h.clock.onSleep {
            running.value?()
            try await Task.sleep(for: .seconds(600))
        }
        let task = Task { await h.publish() }
        running.value = { task.cancel() }

        let outcome = await task.value

        XCTAssertTrue(outcome.other is CancellationError, "\(outcome)")
        XCTAssertEqual(h.clock.sleeps, [1])
        assertEqual(await h.lines().filter { $0 == ingestPoll }.count, 1, "no other ask")
        assertEqual(await h.puts().count, 0, "nothing saved")
    }

    func testAListedArchiveTheNodeDoesNotServeIsNeverSavedUnconfirmed() async throws {
        let h = await harness()
        _ = try await published(h)

        // The node answers 404 for an archive the catalog lists. The archive is pushed again; what never happens is
        // that the 404 is taken for an ingest and a catalog is sent.
        await h.stub.setBlobSizes([nil])
        try await assertUnconfirmed(h)

        assertEqual(await h.pushes(), 2)
        assertEqual(await h.puts().count, 1, "only the first publish's")
        XCTAssertFalse(IrohPublishError.ingestUnconfirmed.asksForUpload)
    }

    // MARK: - The checks before any prompt

    func testArchiveOverTheNodesLimitIsRefusedBeforeUpload() async throws {
        let h = await harness {
            await $0.setNode(200, """
                {"endpointId":"\(CatalogStub.nodeEndpoint)","relayUrl":null,"directAddresses":[],"maxBlobBytes":5}
                """)
        }
        await assertPublish(h, throws: .tooLarge(5))
        assertEqual(await h.pushes(), 0)
        assertEqual(await h.lines(), ["GET /node"])
    }

    func testChecksBeforeAnyNetworkRequest() async throws {
        let cases: [(String, IrohPublishError, PublisherHarness)] = [
            ("no sub", .notSignedIn, PublisherHarness(for: self, token: "not-a-cwt")),
            ("an empty token", .notSignedIn, PublisherHarness(for: self, token: "")),
            ("too large", .tooLarge(4_294_967_295), PublisherHarness(for: self, archiveSize: 4_294_967_296)),
            ("empty", .notAccepted, PublisherHarness(for: self, archiveSize: 0)),
        ]
        for (reason, expected, h) in cases {
            await assertPublish(h, throws: expected, reason)
            assertEqual(await h.lines(), [], "\(reason): no request before the local checks pass")
        }
        let signedOut = PublisherHarness(for: self)
        signedOut.session.value = nil
        await assertPublish(signedOut, throws: .notSignedIn, "no token")
        assertEqual(await signedOut.lines(), [])

        let largest = PublisherHarness(for: self, archiveSize: 4_294_967_295)
        await largest.stub.setBlobSizes([4_294_967_295])
        _ = try await published(largest)
    }

    func testPublishRefusesAnRSAArchiveBeforeAnyRequest() async throws {
        let h = PublisherHarness(for: self, archiveManifest: .success(CatalogFixtures.rsaRecordingManifest))

        await assertPublish(h, throws: .obsoleteEncryption)

        assertEqual(await h.lines(), [], "no request, not even GET /node")
        let signed = await h.node.signed.count
        XCTAssertEqual(signed, 0, "no session signature")
        assertEqual(await h.pushes(), 0, "nothing pushed")

        // A manifest whose key access can't be read isn't called obsolete: the catalog's checks refuse it.
        let unreadable = PublisherHarness(for: self, archiveManifest: .success(
            CatalogFixtures.recordingManifest(attributes: [CatalogFixtures.campaignFQN], kasURLs: [])))
        await assertPublish(unreadable, throws: .catalogChecksFailed, "no key access")
        let lines = await unreadable.lines()
        XCTAssertEqual(lines.first, "GET /node", "the early check leaves it to the catalog's")
        XCTAssertFalse(lines.contains { $0.hasPrefix("POST") || $0.hasPrefix("PUT") }, "nothing uploaded or saved")
    }

    /// Only the packaging makes a recording that can be published, whatever attributes the archive's policy names.
    func testPublishRefusesAnArchiveThatWasNotPackagedBeforeAnyRequest() async throws {
        let analysis = try await SafetyFilter.analyze(videoAt: GoldenMovies.plain, analyzer: StubSensitiveContentAnalyzer(
            findings: .success(SensitiveContentFindings(isSensitive: false, detected: []))))
        let tagged = SafetyFilter.finalize(analysis, tags: ContentDeclaration(nudity: true, violence: false))
        let policies = [
            CatalogFixtures.unpackagedManifest(try TDFPolicyBuilder.policyJSON(
                attributeFQNs: [CatalogFixtures.campaignFQN], tagging: tagged)),
            CatalogFixtures.unpackagedManifest(CatalogFixtures.policyOfBodyAlone),
        ]
        for manifest in policies {
            let h = PublisherHarness(for: self, archiveManifest: .success(manifest))
            await assertPublish(h, throws: .recordingNotPackaged)
            assertEqual(await h.lines(), [], "no request, not even GET /node")
            assertEqual(await h.pushes(), 0)
            XCTAssertEqual(h.passkey.prompts.count, 0)
            XCTAssertEqual(h.approval.calls.count, 0)
        }
    }

    // MARK: - The publishing entitlement

    func testOnlyAPresentClaimWithoutTheEntitlementLacksIt() {
        let entitlement = TestServices.publishEntitlement
        func lacks(_ token: String) -> Bool {
            IrohPublisher.lacksPublishEntitlement(token: token, publishEntitlement: entitlement)
        }
        XCTAssertTrue(lacks(token(entitlements: [])), "an empty claim")
        XCTAssertTrue(lacks(token(entitlements: [CatalogFixtures.campaignFQN])))
        XCTAssertTrue(lacks(token(entitlements: [entitlement + "/"])), "the string must match exactly")
        XCTAssertTrue(lacks(token(entitlements: [entitlement.uppercased()])))
        XCTAssertFalse(lacks(token(entitlements: [entitlement])))
        XCTAssertFalse(lacks(token(entitlements: ["other", entitlement])))
        XCTAssertFalse(lacks(token(entitlements: nil)), "no claim: the node decides")
        XCTAssertFalse(lacks("not-a-cwt"), "unreadable: the node decides")
        XCTAssertFalse(lacks(TestTokens.token(sub: sub, rawEntitlements: [0x61, 0x61])), "a claim that is not a list of text")
    }

    func testPublishWithoutTheEntitlementIsRefusedBeforeAnyRequest() async throws {
        for entitlements in [[], [CatalogFixtures.campaignFQN]] as [[String]] {
            let h = PublisherHarness(for: self, token: token(entitlements: entitlements))
            let phases = Slot<[PublishPhase]>([])

            let outcome = await h.publish(phase: { step in phases.change { $0.append(step) } })

            XCTAssertEqual(outcome.beforeCommit, .entitlementRequired, "\(entitlements)")
            assertEqual(await h.lines(), [], "no request, not even GET /node")
            XCTAssertTrue(h.passkey.prompts.isEmpty, "no passkey sheet")
            XCTAssertEqual(phases.value, [.checking])
            XCTAssertEqual(h.nodeStarts.value, 0)
            XCTAssertEqual(h.archiveHashes.value, 0)
            let signed = await h.node.signed.count
            XCTAssertEqual(signed, 0, "no session signature")
            assertEqual(await h.pushes(), 0, "nothing pushed")
            XCTAssertFalse(h.published.isPublished(sub: sub, contentID: CatalogFixtures.policyID))
        }
    }

    func testTheEntitlementCheckComesAfterTheOtherLocalChecks() async throws {
        let lacking = token(entitlements: [])
        let cases: [(String, IrohPublishError, PublisherHarness)] = [
            ("no sub", .notSignedIn, PublisherHarness(for: self, token: "not-a-cwt")),
            ("too large", .tooLarge(4_294_967_295),
             PublisherHarness(for: self, token: lacking, archiveSize: 4_294_967_296)),
            ("empty", .notAccepted, PublisherHarness(for: self, token: lacking, archiveSize: 0)),
        ]
        for (reason, expected, h) in cases {
            await assertPublish(h, throws: expected, reason)
            assertEqual(await h.lines(), [], "\(reason): no request")
        }
    }

    func testPublishWithTheEntitlementOrWithoutTheClaimPublishes() async throws {
        for entitlements in [["other", TestServices.publishEntitlement], nil] as [[String]?] {
            let h = await harness()
            h.session.value = token(entitlements: entitlements)
            let entry = try await published(h, "entitlements \(String(describing: entitlements))")
            assertEqual(Array(await h.lines().prefix(4)), ["GET /node", catalogRead, ownerRead, "POST /publish/sessions"])
            XCTAssertEqual(h.passkey.prompts.count, 1)
            XCTAssertTrue(h.isPublished(entry.contentID))
        }
    }

    func testRemoveWithoutTheEntitlementIsRefusedBeforeAnyRequestAndKeepsTheRecord() async throws {
        let h = await harness()
        let contentID = try await published(h).contentID
        let before = await h.lines().count
        let prompts = h.passkey.prompts.count
        let phases = Slot<[CatalogUpdatePhase]>([])

        h.session.value = token(entitlements: [])
        do {
            try await h.publisher.remove(contentID: contentID, phase: { step in phases.change { $0.append(step) } })
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? IrohPublishError, .entitlementRequired)
        }
        assertEqual(await h.lines(after: before), [], "no request")
        XCTAssertEqual(h.passkey.prompts.count, prompts, "no passkey sheet")
        XCTAssertEqual(phases.value, [], "no phase")
        XCTAssertTrue(h.isPublished(contentID), "the record is kept")

        // With the entitlement back (a fresh sign-in), the same removal goes through.
        h.session.value = token(entitlements: [TestServices.publishEntitlement])
        try await h.publisher.remove(contentID: contentID)
        XCTAssertFalse(h.isPublished(contentID))
    }

    // MARK: - Emptying the catalog of an account about to be deleted

    func testClearCatalogEmptiesItAndForgetsTheAccountsRecords() async throws {
        let h = await harness()

        // No catalog yet: nothing but the pointer read.
        assertEqual(try await h.publisher.clearCatalog(of: sub), false)
        assertEqual(await h.lines(), [catalogRead])

        let contentID = try await published(h).contentID
        XCTAssertTrue(h.isPublished(contentID))
        XCTAssertEqual(h.publisher.publishedLinks(sub: sub).keys.sorted(), [contentID])

        assertEqual(try await h.publisher.clearCatalog(of: sub), true)
        assertEqual(try await h.listed(), [])
        XCTAssertTrue(h.publishedContentIDs.isEmpty, "this device's records of the account are forgotten")
        XCTAssertTrue(h.publisher.publishedLinks(sub: sub).isEmpty, "and its links to the recordings' files")

        // Emptied already.
        assertEqual(try await h.publisher.clearCatalog(of: sub), false)
    }

    /// Nothing about the stored catalog stops the end of an account. Every other way to empty it is held to it.
    func testClearCatalogEmptiesOneThisDeviceCannotGoOnFrom() async throws {
        let h = await harness()
        await h.stub.setPointer(seq: CatalogSeqStore.unverifiedReach * 9, envelope: try await CatalogFixtures.envelope(listing: ["rec-a"]))
        h.identityKeys.set(.notListed)
        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, .storedCatalogOutOfReach(.unverified), "\(outcome)")
        do {
            _ = try await h.publisher.catalog.removeAll(for: sub)
            XCTFail("emptied")
        } catch {
            XCTAssertEqual(error as? CatalogTagError, .storedCatalogOutOfReach(.unverified))
        }
        XCTAssertEqual(h.passkey.prompts.count, 0)

        assertEqual(try await h.publisher.clearCatalog(of: sub), true)
        XCTAssertEqual(h.passkey.prompts.count, 1)
        assertEqual(try await h.listed(), [])
    }

    /// What `clearCatalog(of:)` throws.
    private func clearFailure(_ h: PublisherHarness, of account: String, file: StaticString = #filePath,
                              line: UInt = #line) async -> (any Error)? {
        do {
            let cleared = try await h.publisher.clearCatalog(of: account)
            XCTFail("expected a refusal, got \(cleared)", file: file, line: line)
            return nil
        } catch {
            return error
        }
    }

    func testClearCatalogTellsASessionThatCannotBeReadFromNoSession() async throws {
        // The stored session as its two readers give it: the plain one answers nil for a read that failed.
        let session = Slot(StoredSession.value(PublisherHarness.validToken))
        let h = PublisherHarness(for: self, sessionToken: { session.value })
        await h.stub.setBlobSizes([PublisherHarness.size])
        let contentID = try await published(h).contentID
        let requests = await h.lines().count

        // The read fails: not "signed out", which would say there is nothing to clear.
        session.value = .unreadable
        let unreadable = await clearFailure(h, of: sub)
        XCTAssertEqual(unreadable as? CatalogSessionUnknown, CatalogSessionUnknown())
        assertEqual(await h.lines(after: requests), [], "no request")
        XCTAssertTrue(h.isPublished(contentID), "the record is kept")

        session.value = .none
        let signedOut = await clearFailure(h, of: sub)
        XCTAssertEqual(signedOut as? IrohPublishError, .notSignedIn)

        // Readable again, the catalog is emptied.
        session.value = .value(PublisherHarness.validToken)
        assertEqual(try await h.publisher.clearCatalog(of: sub), true)
    }

    func testClearCatalogSaysTheSessionIsUnknownWhenItIsGoneAfterItsFirstRead() async throws {
        let valid = PublisherHarness.validToken
        let h = PublisherHarness(for: self, sessionToken: { .value(valid) })
        await h.stub.setBlobSizes([PublisherHarness.size])
        let contentID = try await published(h).contentID

        // The first read finds this account's session, every later one none: that is not a signed-out account with
        // nothing to clear.
        h.session.value = ""
        let failure = await clearFailure(h, of: sub)

        XCTAssertEqual(failure as? CatalogSessionUnknown, CatalogSessionUnknown())
        assertEqual(await h.puts().count, 1, "nothing saved but the publish")
        h.session.value = valid
        XCTAssertTrue(h.isPublished(contentID), "the record is kept")
    }

    func testClearCatalogFailsBeforeAnyPromptWithoutTheEntitlementAndKeepsTheRecords() async throws {
        let h = await harness()
        let contentID = try await published(h).contentID
        let prompts = h.passkey.prompts.count

        h.session.value = token(entitlements: [])
        let failure = await clearFailure(h, of: sub)

        XCTAssertEqual(failure as? IrohPublishError, .entitlementRequired)
        XCTAssertEqual(h.passkey.prompts.count, prompts)
        assertEqual(await h.puts().count, 1, "nothing saved but the publish")
        XCTAssertTrue(h.isPublished(contentID), "the record is kept")

        // Another account signed in meanwhile: its catalog is never touched.
        h.session.value = token(entitlements: [TestServices.publishEntitlement])
        let requests = await h.lines().count
        let otherAccount = await clearFailure(h, of: otherSub)
        XCTAssertEqual(otherAccount as? IrohPublishError, .notSignedIn)
        assertEqual(await h.lines(after: requests), [], "no request")
    }

    // MARK: - Failures

    func testNodeAndSessionFailuresMapToTheirErrors() async throws {
        let cases: [(String, IrohPublishError, (CatalogStub) async -> Void)] = [
            ("node 503", .serviceUnreachable, { await $0.setNode(503, #"{"error":"down"}"#) }),
            ("unreadable node", .serviceUnreachable, { await $0.setNode(200, "not json") }),
            ("malformed endpoint", .serviceUnreachable,
             { await $0.setNode(200, #"{"endpointId":"short","relayUrl":null,"directAddresses":[]}"#) }),
            ("401", .signInExpired, { await $0.setSession(401, error: "invalid token") }),
            ("entitlement", .entitlementRequired, { await $0.setSession(403, error: "publishing entitlement required") }),
            ("suspended", .suspended, { await $0.setSession(403, error: "publishing suspended") }),
            ("bad signature", .notAccepted, { await $0.setSession(403, error: "signature does not match endpointId") }),
            ("502", .serviceUnreachable, { await $0.setSession(502, error: "storage unavailable") }),
        ]
        for (reason, expected, arrange) in cases {
            await assertPublish(await harness(arrange), throws: expected, reason)
        }

        let unsigned = await harness()
        await unsigned.node.fail(with: CocoaError(.featureUnsupported))
        await assertPublish(unsigned, throws: .nodeDidNotStart, "the local node can't sign")
        assertEqual(await unsigned.pushes(), 0)

        let failing = await harness()
        await failing.node.setPushResult(.failure(URLError(.timedOut)))
        await assertPublish(failing, throws: .notAccepted, "push failed")

        let unreachable = await harness()
        unreachable.wire.before { _ in throw URLError(.cannotConnectToHost) }
        await assertPublish(unreachable, throws: .serviceUnreachable, "no connection")
    }

    func testCatalogFailureAfterIngestLeavesThePublicationToRetry() async throws {
        let h = await harness { await $0.failV2Puts(status: 503, error: "storage unavailable", times: 1) }
        let outcome = await h.publish()
        // A failure at the commit keeps what the retry needs.
        let failure = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        XCTAssertEqual(failure.error, .serviceUnreachable)
        XCTAssertNotNil(failure.prepared)
        let publication = failure.publication
        XCTAssertEqual(publication.payloadHash, archiveHash)
        XCTAssertFalse(h.isPublished(publication.contentID))

        let retry = await harness()
        try await retry.publisher.list(publication)
        assertEqual(await retry.lines(), [catalogRead, catalogRead, catalogPut],
                    "the retry reads, merges, signs and saves the catalog")
        assertEqual(await retry.pushes(), 0, "and pushes nothing")
        XCTAssertTrue(retry.isPublished(publication.contentID))
    }

    /// The node asks for a push only when it lacks something of the archive.
    func testOnlyAnArchiveTheNodeLacksSomethingOfAsksForAnUpload() {
        let uploads: Set<IrohPublishError> = [.recordingHasNoOwner, .manifestNotStored]
        for error in Self.everyError {
            XCTAssertEqual(error.asksForUpload, uploads.contains(error), "\(error)")
        }
    }

    func testAnErrorsDescriptionNeverCarriesATitle() {
        for error in Self.everyError {
            XCTAssertFalse("\(error)".contains("Old take"), "\(error)")
        }
        XCTAssertEqual("\(IrohPublishError.recordingBelongsToAnotherAccount(title: "Old take"))",
                       "recordingBelongsToAnotherAccount")
    }

    private static let everyError: [IrohPublishError] = [
        .notSignedIn, .nodeDidNotStart, .unexpectedNode, .tooLarge(4_294_967_295), .serviceUnreachable, .signInExpired,
        .entitlementRequired, .suspended, .deviceNotVerified, .notAccepted, .catalogUnreadable, .catalogNeedsNewerApp,
        .catalogFull, .catalogTooLarge, .signingCancelled, .signingFailed, .wrongPasskey, .passkeyNotAccepted,
        .identityUnreachable, .catalogConflict, .outcomeUnknown, .noAudience, .notEntitledToCatalog, .catalogUnopenable,
        .entryUnopenable,
        .recordingLacksCampaign(title: "Old take"), .recordingLacksCampaign(title: "Old take", listed: true),
        .recordingLacksCreatorAttribute(title: "Old take"), .recordingLacksCreatorAttribute(title: "Old take", listed: true),
        .recordingLacksPurchaseAttribute(title: "Old take"), .recordingLacksEveryoneAttribute(title: "Old take"),
        .recordingPredatesEveryoneCatalog(title: "Old take", joinsAsPaid: true), .catalogOpenToEveryone,
        .everyoneNotPermitted, .everyoneUnchecked, .missingManifest(title: "Old take"), .catalogChecksFailed,
        .obsoleteEncryption, .recordingNotPackaged, .obsoleteCryptoListed(count: 2), .invalidPolicyID, .policyIDRefused, .otherEntryRefused,
        .listedEntryRefused(title: "Old take"), .listedEntryRefused(title: nil), .payloadNotIngested,
        .ingestUnconfirmed,
        .recordingBelongsToAnotherAccount(title: "Old take"), .recordingHasNoOwner, .manifestNotStored, .contentBlocked,
    ]

    // MARK: - Removals

    func testRemoveUploadsTheCatalogWithoutTheEntryAndForgetsIt() async throws {
        let h = await harness()
        let contentID = try await published(h).contentID
        let before = await h.lines().count

        try await h.publisher.remove(contentID: contentID)
        let lines = await h.lines(after: before)
        XCTAssertEqual(lines.last, catalogPut)
        XCTAssertFalse(lines.contains("GET /node") || lines.contains("POST /publish/sessions"),
                       "a removal neither asks for the node nor opens a session")
        assertEqual(try await h.listed(), [])
        XCTAssertFalse(h.isPublished(contentID))
        let signed = await h.node.signed.count
        XCTAssertEqual(signed, 1, "only the publish signed")

        // An unlisted contentID uploads nothing and is forgotten.
        h.published.record(sub: sub, contentID: "rec-gone", payloadHash: CatalogFixtures.recordedHashA)
        let puts = await h.puts().count
        try await h.publisher.remove(contentID: "rec-gone")
        assertEqual(await h.puts().count, puts)
        XCTAssertFalse(h.isPublished("rec-gone"))
    }

    func testFailedRemovalKeepsTheRecord() async throws {
        let h = await harness()
        let contentID = try await published(h).contentID
        await h.stub.failV2Puts(status: 401, error: "invalid token", times: 99)
        do {
            try await h.publisher.remove(contentID: contentID)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? IrohPublishError, .signInExpired)
        }
        XCTAssertTrue(h.isPublished(contentID))
    }

    // MARK: - Renames

    /// What a rename of the listed recording to "New" ends in; nil when it succeeded.
    private func renameError(_ h: PublisherHarness, _ contentID: String, for account: String = TestTokens.sub,
                             phase: @escaping CatalogTagService.PhaseHandler = { _ in }) async throws -> IrohPublishError? {
        do {
            try await h.publisher.rename(contentID: contentID, title: XCTUnwrap(RecordingTitle("New")), for: account, phase: phase)
            return nil
        } catch {
            return try XCTUnwrap(error as? IrohPublishError, "\(error)")
        }
    }

    /// An app can tell the creator that the recording is gone, or that nothing was to change.
    func testARenameSaysWhetherItChangedTheCatalog() async throws {
        let h = await harness()
        let contentID = try await published(h).contentID
        let new = try XCTUnwrap(RecordingTitle("New"))
        assertEqual(try await h.publisher.rename(contentID: contentID, title: new, for: sub), true)
        assertEqual(try await h.publisher.rename(contentID: contentID, title: new, for: sub), false, "it has the title")

        await h.stub.setPointer(seq: 40, envelope: try await CatalogFixtures.envelope(listing: ["rec-other"]))
        let prompts = h.passkey.prompts.count
        assertEqual(try await h.publisher.rename(contentID: contentID, title: XCTUnwrap(RecordingTitle("Newer")), for: sub), false,
                    "another device removed it")
        XCTAssertEqual(h.passkey.prompts.count, prompts, "nothing signed")
    }

    func testARenameUploadsNothingAndKeepsThisDevicesRecords() async throws {
        let h = await harness()
        let contentID = try await published(h).contentID
        let (kept, links) = (h.published.contentIDs(sub: sub), h.published.links(sub: sub))
        let (before, starts, hashes) = (await h.lines().count, h.nodeStarts.value, h.archiveHashes.value)
        let approvals = h.approval.calls.count
        let phases = Slot<[CatalogUpdatePhase]>([])

        assertEqual(try await renameError(h, contentID, phase: { step in phases.change { $0.append(step) } }), nil)

        let paths = await h.lines(after: before).map { $0.split(separator: "/")[1] }
        XCTAssertEqual(Set(paths), ["v2", "catalog-documents"], "no node, session, owner or blob request")
        XCTAssertEqual(h.nodeStarts.value, starts)
        XCTAssertEqual(h.archiveHashes.value, hashes, "neither the node nor the archive was used")
        XCTAssertEqual(h.approval.calls.count, approvals, "nothing is uploaded, so nothing is to approve")
        XCTAssertEqual(phases.value, [.readingCatalog, .signing, .saving])
        XCTAssertEqual(h.passkey.prompts.count, 2, "one for the publish, one for the rename")
        XCTAssertEqual(h.published.contentIDs(sub: sub), kept)
        XCTAssertEqual(h.published.links(sub: sub), links)
        let entry = try unwrapped(try await h.stub.currentCatalog()?.entries.first)
        assertEqual(try await CatalogFixtures.metadata(of: entry).title, "New")
    }

    func testARenamesFailuresReadAsARemovalsDo() async throws {
        let answers: [(status: Int, message: String, expected: IrohPublishError)] = [
            (401, "token expired", .signInExpired),
            (403, "publishing entitlement required", .entitlementRequired),
            (403, "publishing suspended", .suspended),
            (403, "content is blocked", .contentBlocked),
            (409, "seq must be greater than 1", .catalogConflict),
            (503, "unavailable", .serviceUnreachable),
        ]
        for answer in answers {
            let h = await harness()
            let contentID = try await published(h).contentID
            await h.stub.failV2Puts(status: answer.status, error: answer.message, times: 2)
            assertEqual(try await renameError(h, contentID), answer.expected, answer.message)
            XCTAssertTrue(h.isPublished(contentID))
        }

        let cancelled = await harness()
        let listed = try await published(cancelled).contentID
        cancelled.passkey.behavior = .cancel
        assertEqual(try await renameError(cancelled, listed), .signingCancelled)
    }

    /// Another account or none signed in, and a token without the publishing entitlement, stop it before any request or prompt.
    func testARenameNeedsTheAccountAndItsEntitlement() async throws {
        let h = await harness()
        let contentID = try await published(h).contentID
        let before = await h.lines().count
        assertEqual(try await renameError(h, contentID, for: "arkavo:other"), .notSignedIn)
        h.session.value = nil
        assertEqual(try await renameError(h, contentID), .notSignedIn)
        h.session.value = token(entitlements: ["other"])
        assertEqual(try await renameError(h, contentID), .entitlementRequired)
        assertEqual(await h.lines(after: before), [], "no request")
        XCTAssertEqual(h.passkey.prompts.count, 1, "only the publish's")
    }

    // MARK: - Links and the sign-in

    func testCreatorAndContentLinks() throws {
        let links = CreatorLinks(baseURL: try XCTUnwrap(URL(string: "https://app.arkavo.com")))
        XCTAssertEqual(links.creatorLink(sub: sub, handle: nil, includesHandle: true).absoluteString,
                       "https://app.arkavo.com/creator?sub=\(sub)")
        XCTAssertEqual(links.contentLink(sub: "arkavo:me", contentID: "rec-1").absoluteString,
                       "https://app.arkavo.com/content?sub=arkavo:me&id=rec-1")
        XCTAssertEqual(links.creatorLink(sub: "a&b=c", handle: nil, includesHandle: true).absoluteString,
                       "https://app.arkavo.com/creator?sub=a%26b%3Dc")
    }

    func testSignInNeedsRenewalWithinTheMargin() {
        XCTAssertEqual(IrohPublisher.signInMargin, 900)
        let exp: UInt32 = 1_792_371_723
        let expiry = Date(timeIntervalSince1970: TimeInterval(exp))
        let token = TestTokens.token(sub: sub, exp: exp)
        func needs(_ token: String?, _ now: Date) -> Bool { IrohPublisher.signInNeedsRenewal(token: token, now: now) }

        XCTAssertFalse(needs(token, expiry - 901), "more than 15 minutes left")
        XCTAssertTrue(needs(token, expiry - 900), "exactly 15 minutes left")
        XCTAssertTrue(needs(token, expiry + 1), "expired")
        XCTAssertTrue(needs(TestTokens.token(sub: sub), expiry - 3600), "no exp counts as expired")
        XCTAssertFalse(needs(nil, expiry), "no token: the action's notSignedIn path")
        XCTAssertFalse(needs("not-a-cwt", expiry), "no sub: the action's notSignedIn path")
    }

    func testAUsableTokenAfterASignInIsUnexpiredAndOutsideTheMarginOrNew() {
        let exp: UInt32 = 1_792_371_723
        let expiry = Date(timeIntervalSince1970: TimeInterval(exp))
        let old = TestTokens.token(sub: sub, exp: exp)
        func reason(_ token: String?, previous: String?, _ now: Date) -> UnusableSignIn? {
            IrohPublisher.unusableSignIn(token: token, previous: previous, now: now)
        }

        XCTAssertNil(reason(old, previous: old, expiry - 901), "outside the margin")
        XCTAssertEqual(reason(old, previous: old, expiry - 900), .notRenewed, "the sign-in left the previous token")
        // A fresh token inside the margin (a fast clock, or a short token lifetime) still carries the action.
        let fresh = TestTokens.token(sub: sub, exp: exp + 60)
        XCTAssertNil(reason(fresh, previous: old, expiry - 900))
        XCTAssertNil(reason(fresh, previous: nil, expiry - 900), "a sign-in from signed out")
        XCTAssertEqual(reason(fresh, previous: old, expiry + 61), .expired)
        XCTAssertEqual(reason(nil, previous: old, expiry - 3600), .noToken)
        XCTAssertEqual(reason("not-a-cwt", previous: old, expiry - 3600), .noSubject)
    }
}

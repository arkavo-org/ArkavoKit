import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// What an app that publishes sees of a whole publish: its own say before an upload, the phases in order, a
/// cancellation at each step, an upload it lists later, the node it expects, and when a device token is asked for.
@MainActor
final class PublishingFlowTests: XCTestCase {
    private typealias AppError = PublisherHarness.AppError
    private typealias Slot = PublisherHarness.Slot

    private let sub = TestTokens.sub
    private let policyID = CatalogFixtures.policyID
    private let archiveHash = PublisherHarness.hash
    private var ownerRead: String { "GET /publish/recordings/\(archiveHash)" }
    private var ingestPoll: String { "GET /blobs/\(archiveHash)" }
    private var catalogRead: String { "GET /v2/catalogs/\(sub)" }
    private var catalogPut: String { "PUT /v2/catalogs/\(sub)" }

    /// A harness whose node confirms an ingest at the first ask.
    private func harness(expectedNodeID: String? = nil) async -> PublisherHarness {
        let h = PublisherHarness(for: self, expectedNodeID: expectedNodeID)
        await h.stub.setBlobSizes([PublisherHarness.size])
        return h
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

    /// Everything a publish does that someone outside the publisher sees, in order.
    private func record(_ h: PublisherHarness) -> Slot<[String]> {
        let events = Slot<[String]>([])
        h.approval.onCall { number in events.change { $0.append("approval \(number)") } }
        h.passkey.whileOpen = { events.change { $0.append("prompt") } }
        h.deviceToken.onCall { _ in events.change { $0.append("device token") } }
        h.wire.before { request in
            events.change { $0.append("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")") }
        }
        return events
    }

    // MARK: - The app's own say

    func testTheAppIsAskedBeforeThePromptAndAgainFirstInTheUpload() async throws {
        let h = await harness()
        let events = record(h)

        let outcome = await h.publish()

        XCTAssertNotNil(outcome.entry, "\(outcome)")
        XCTAssertEqual(Array(events.value.prefix(7)), [
            "GET /node", catalogRead, "approval 1", "prompt", "approval 2", "device token", ownerRead,
        ])
        let call = PublisherHarness.Approval.Call(manifestJSON: CatalogFixtures.recordingManifest,
                                                  authToken: PublisherHarness.validToken)
        XCTAssertEqual(h.approval.calls, [call, call], "the archive's manifest as stored, and the session token")
    }

    func testEachUploadAsksWithTheManifestAndTheTokenOfThatMoment() async throws {
        let h = await harness()
        let (session, archiveManifest) = (h.session, h.archiveManifest)
        let renewed = TestTokens.token(sub: sub, exp: PublisherHarness.expiry + 60)
        // The session is renewed and the archive written again while the prompt is up.
        h.passkey.whileOpen = {
            session.value = renewed
            archiveManifest.value = .success(CatalogFixtures.otherPolicyManifest)
        }

        _ = await h.publish()

        XCTAssertEqual(h.approval.calls, [
            .init(manifestJSON: CatalogFixtures.recordingManifest, authToken: PublisherHarness.validToken),
            .init(manifestJSON: CatalogFixtures.otherPolicyManifest, authToken: renewed),
        ])
    }

    func testARefusalReachesTheAppUnchangedAndNothingIsSentAfterIt() async throws {
        // The second is an error the publisher has its own reading of when a request throws it.
        let refusals: [any Error & Equatable] = [AppError(code: 7), URLError(.timedOut)]
        for refusal in refusals {
            for (refused, prompts) in [(1, 0), (2, 1)] {
                let reason = "\(type(of: refusal)) at call \(refused)"
                let h = await harness()
                h.approval.onCall { number in
                    if number == refused { throw refusal }
                }

                let outcome = await h.publish()

                assertSame(outcome.other, refusal, "\(reason): \(outcome)")
                XCTAssertEqual(h.approval.calls.count, refused, reason)
                XCTAssertEqual(h.passkey.prompts.count, prompts, reason)
                assertEqual(await h.lines(), ["GET /node", catalogRead], reason)
                XCTAssertEqual(h.deviceToken.calls, [], "\(reason): no device token")
                assertEqual(await h.pushes(), 0, reason)
                XCTAssertFalse(h.isPublished(policyID), reason)
            }
        }
    }

    /// `error` is the value `expected`, of the same type.
    private func assertSame<Expected: Error & Equatable>(_ error: (any Error)?, _ expected: Expected, _ message: String,
                                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(error as? Expected, expected, message, file: file, line: line)
    }

    // MARK: - Phases

    func testAWholePublishPassesItsPhasesInOrder() async throws {
        let h = await harness()
        let phases = Slot<[PublishPhase]>([])
        let outcome = await h.publish(phase: { step in phases.change { $0.append(step) } })
        XCTAssertNotNil(outcome.entry, "\(outcome)")
        XCTAssertEqual(phases.value, [.checking, .readingCatalog, .signing,
                                      .uploading(sent: nil, total: PublisherHarness.size), .confirming, .saving])
    }

    // MARK: - Cancellation

    /// A publish in a task of its own, which `arrange`'s closure cancels.
    private func publishCancelled(_ h: PublisherHarness,
                                  arrange: (_ cancel: @escaping @Sendable () -> Void) async -> Void) async
        -> PublisherHarness.Outcome {
        let running = Slot<(@Sendable () -> Void)?>(nil)
        await arrange { running.value?() }
        // The task starts on this actor, so not before the `await` below.
        let task = Task { await h.publish() }
        running.value = { task.cancel() }
        return await task.value
    }

    func testAPublishCancelledWhileItIsPreparedIsACancellation() async throws {
        let cases: [(String, Int, (PublisherHarness, @escaping @Sendable () -> Void) -> Void)] = [
            ("asking for the node", 0, { h, cancel in
                h.wire.before { request in
                    guard request.url?.path == "/node" else { return }
                    cancel()
                    throw URLError(.cancelled)
                }
            }),
            ("reading the catalog", 0, { h, cancel in
                h.wire.before { request in
                    guard request.url?.path.hasPrefix("/v2/catalogs/") == true else { return }
                    cancel()
                    throw URLError(.cancelled)
                }
            }),
            ("signing", 1, { h, cancel in h.passkey.whileOpen = { cancel() } }),
        ]
        for (reason, prompts, arrange) in cases {
            let h = await harness()
            let outcome = await publishCancelled(h) { arrange(h, $0) }
            XCTAssertTrue(outcome.other is CancellationError, "\(reason): \(outcome)")
            XCTAssertEqual(h.passkey.prompts.count, prompts, reason)
            let lines = await h.lines()
            XCTAssertFalse(lines.contains { !$0.hasPrefix("GET ") }, "\(reason): nothing sent")
            assertEqual(await h.pushes(), 0, reason)
        }
    }

    func testAPublishCancelledWhileItUploadsIsACancellation() async throws {
        // What a push throws when its task is cancelled, and one that fails in its own way.
        for error in [CancellationError(), URLError(.networkConnectionLost)] as [any Error] {
            let h = await harness()
            await h.node.setPushResult(.failure(error))
            let outcome = await publishCancelled(h) { await h.node.onPush($0) }
            XCTAssertTrue(outcome.other is CancellationError, "\(error): \(outcome)")
            assertEqual(await h.pushes(), 1, "\(error)")
            assertEqual(await h.lines().last, "POST /publish/sessions", "\(error): nothing after the push")
            XCTAssertFalse(h.isPublished(policyID), "\(error)")
        }
    }

    func testAPublishCancelledWhileItIsConfirmedIsACancellationAndLeavesWhatFinishesIt() async throws {
        let h = await harness()
        let uploaded = Slot<[UnlistedPublication]>([])
        let running = Slot<(@Sendable () -> Void)?>(nil)
        h.wire.before { request in
            guard request.url?.path.hasPrefix("/blobs/") == true else { return }
            running.value?()
            throw URLError(.cancelled)
        }
        let task = Task { await h.publish(onUploaded: { unlisted in uploaded.change { $0.append(unlisted) } }) }
        running.value = { task.cancel() }

        let outcome = await task.value

        XCTAssertTrue(outcome.other is CancellationError, "\(outcome)")
        assertEqual(await h.puts().count, 0, "nothing saved")
        XCTAssertEqual(h.clock.sleeps, [], "and no other ask")
        // The archive is on the node, so the app got what lists it later.
        XCTAssertEqual(uploaded.value.map(\.payloadHash), [archiveHash])
        let later = PublisherHarness(for: self, stub: h.stub, defaults: h.defaults, manifests: h.manifests)
        _ = try await later.publisher.list(try XCTUnwrap(uploaded.value.first))
        assertEqual(try await later.listed(), [policyID])
    }

    // MARK: - A catalog update without an answer

    func testAnUpdateSentWithoutAnAnswerHasAnUnknownOutcome() async throws {
        let put = catalogPut
        for cancels in [false, true] {
            let h = await harness()
            // The node takes the update, then the connection is gone, or the task is cancelled.
            let outcome = await publishCancelled(h) { cancel in
                h.wire.after { request in
                    guard "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")" == put else { return }
                    if cancels { cancel() }
                    throw URLError(cancels ? .cancelled : .networkConnectionLost)
                }
            }
            let failure = try XCTUnwrap(outcome.atCommit, "cancels \(cancels): \(outcome)")
            XCTAssertEqual(failure.error, .outcomeUnknown, "cancels \(cancels)")
            XCTAssertNotNil(failure.prepared, "cancels \(cancels): the update is kept")
            assertEqual(try await h.listed(), [policyID], "cancels \(cancels): the node has it")
            XCTAssertFalse(h.isPublished(policyID), "cancels \(cancels): not known here")
        }
    }

    func testAnUpdateThatNeverLeftIsThrownAsTheConnectionsFailure() async throws {
        let put = catalogPut
        let h = await harness()
        h.wire.before { request in
            if "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")" == put { throw URLError(.cannotConnectToHost) }
        }

        // The catalog service throws it as it is.
        let prepared = try await h.catalog.prepare(.list(CatalogFixtures.publication("rec-a")), beforeSigning: { _ in })
        let thrown = await failure { try await h.catalog.commit(prepared) }
        XCTAssertEqual((thrown as? URLError)?.code, .cannotConnectToHost, "\(String(describing: thrown))")

        // The publisher says that the node can't be reached, and keeps the update for the retry.
        let outcome = await h.publish()
        let failed = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        XCTAssertEqual(failed.error, .serviceUnreachable)
        XCTAssertNotNil(failed.prepared)
        assertEqual(await h.puts().count, 0)
    }

    // MARK: - Finishing a publish later

    /// A publish whose archive is on the node and whose catalog update the node didn't take, and what it left.
    private func uploadedOnly() async throws -> (harness: PublisherHarness, unlisted: UnlistedPublication) {
        let h = await harness()
        await h.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        let uploaded = Slot<[UnlistedPublication]>([])
        let outcome = await h.publish(onUploaded: { unlisted in uploaded.change { $0.append(unlisted) } })
        let failure = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        let unlisted = failure.unlisted
        XCTAssertEqual(uploaded.value, [unlisted], "the same value the app got after the push")
        return (h, unlisted)
    }

    /// A publisher made after a relaunch: the same node, records and manifests, and nothing else kept.
    private func relaunched(_ h: PublisherHarness, token: String? = nil) -> PublisherHarness {
        PublisherHarness(for: self, token: token, stub: h.stub, defaults: h.defaults, manifests: h.manifests)
    }

    func testAnUploadWhoseCatalogUpdateFailedIsListedLaterByAnotherPublisher() async throws {
        let (first, unlisted) = try await uploadedOnly()
        XCTAssertEqual(unlisted, UnlistedPublication(
            policyID: policyID, payloadHash: archiveHash, payloadSize: UInt64(PublisherHarness.size),
            title: "Studio session", publishedAt: PublisherHarness.now,
            recordingKey: CatalogContentID.fileKey(forRecordingFileName: PublisherHarness.fileName), account: sub))
        let kept = try JSONDecoder().decode(UnlistedPublication.self, from: JSONEncoder().encode(unlisted))
        XCTAssertEqual(kept, unlisted)

        let h = relaunched(first)
        let before = await h.lines().count
        let phases = Slot<[PublishPhase]>([])
        let entry = try await h.publisher.list(kept, phase: { step in phases.change { $0.append(step) } })

        XCTAssertEqual(entry.contentID, policyID)
        XCTAssertEqual(entry.sub, sub)
        XCTAssertEqual(h.passkey.prompts.count, 1, "one prompt")
        XCTAssertEqual(h.approval.calls.count, 1, "asked before it")
        assertEqual(await h.pushes(), 0, "no push")
        assertEqual(await h.lines(after: before), [ingestPoll, catalogRead, catalogRead, catalogPut])
        XCTAssertEqual(phases.value, [.checking, .readingCatalog, .signing, .saving])
        assertEqual(try await h.listed(), [policyID])
        let listed = try unwrapped(try await h.stub.currentCatalog()?.entries.first)
        assertEqual(try await CatalogFixtures.metadata(of: listed).title, "Studio session")
        XCTAssertTrue(h.isPublished(policyID))
    }

    func testAnotherAccountCannotListTheUpload() async throws {
        let (first, unlisted) = try await uploadedOnly()
        for token in [TestTokens.token(sub: TestTokens.owner, exp: PublisherHarness.expiry), "not-a-cwt"] {
            let h = relaunched(first, token: token)
            let before = await h.lines().count
            let refused = await failure { try await h.publisher.list(unlisted) }
            XCTAssertEqual(refused as? IrohPublishError, .notSignedIn)
            assertEqual(await h.lines(after: before), [], "no request")
            XCTAssertEqual(h.passkey.prompts.count, 0)
        }
    }

    func testAnUploadTheNodeNoLongerHoldsIsNotListed() async throws {
        let (first, unlisted) = try await uploadedOnly()
        for (reason, size) in [("no such blob", nil), ("another size", 7)] as [(String, Int64?)] {
            let h = relaunched(first)
            await h.stub.setBlobSizes([size])
            let before = await h.lines().count
            let refused = await failure(reason) { try await h.publisher.list(unlisted) }
            XCTAssertEqual(refused as? IrohPublishError, .payloadNotIngested, reason)
            assertEqual(await h.lines(after: before), [ingestPoll], reason)
            XCTAssertEqual(h.passkey.prompts.count, 0, reason)
        }
        // A node that gives no answer is not one that lost the archive.
        let h = relaunched(first)
        h.wire.before { _ in throw URLError(.timedOut) }
        let unanswered = await failure { try await h.publisher.list(unlisted) }
        XCTAssertEqual(unanswered as? IrohPublishError, .serviceUnreachable)
    }

    func testAnUploadWhoseManifestNoSourceHasIsNotListed() async throws {
        let (first, unlisted) = try await uploadedOnly()
        let h = PublisherHarness(for: self, stub: first.stub, defaults: first.defaults)
        let before = await h.lines().count
        let refused = await failure { try await h.publisher.list(unlisted) }
        XCTAssertEqual(refused as? IrohPublishError, .missingManifest(title: "Studio session"))
        assertEqual(await h.lines(after: before), [ingestPoll])
        XCTAssertEqual(h.passkey.prompts.count, 0)
    }

    // MARK: - The node the app expects

    func testAnotherNodeThanTheExpectedOneIsRefusedBeforeThePrompt() async throws {
        let h = await harness(expectedNodeID: String(repeating: "ab", count: 32))
        let outcome = await h.publish()
        XCTAssertEqual(outcome.beforeCommit, .unexpectedNode, "\(outcome)")
        assertEqual(await h.lines(), ["GET /node"])
        XCTAssertEqual(h.passkey.prompts.count, 0)
        XCTAssertEqual(h.approval.calls, [])
        XCTAssertEqual(h.nodeStarts.value, 0, "the app's own node isn't asked for")
        assertEqual(await h.pushes(), 0)

        let expected = await harness(expectedNodeID: CatalogStub.nodeEndpoint)
        let published = await expected.publish()
        XCTAssertNotNil(published.entry, "\(published)")
    }

    // MARK: - The device token

    func testTheDeviceTokenIsAskedForBeforeTheSessionAndAgainBeforeTheUpdate() async throws {
        let h = await harness()
        let events = record(h)

        let outcome = await h.publish()

        XCTAssertNotNil(outcome.entry, "\(outcome)")
        XCTAssertEqual(events.value.filter { !$0.hasPrefix("GET ") }, [
            "approval 1", "prompt", "approval 2",
            "device token", "POST /publish/sessions",
            // For the wait until the node records the owner.
            "device token",
            "device token", catalogPut,
        ])
        XCTAssertEqual(Array(events.value.suffix(2)), ["device token", catalogPut], "right before the update")
    }
}

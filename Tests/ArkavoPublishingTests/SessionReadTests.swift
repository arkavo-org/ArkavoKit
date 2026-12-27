import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// The session an app reads through an async provider of its own: whole flows over one on the main actor, and the token
/// of the moment after a wait for a person.
@MainActor
final class SessionReadTests: CatalogTagServiceTestCase {
    private typealias Slot = PublisherHarness.Slot

    /// An app's session store on the main actor, whose reads wait for its gate.
    @MainActor
    private final class Gate {
        private(set) var reads = 0

        func pass() async {
            await Task.yield()
            reads += 1
        }
    }

    // MARK: - Whole flows

    func testAPublishARemovalAndAClearRunOverAMainActorSession() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        let gate = Gate()
        h.sessionRead.value = { await gate.pass() }

        let outcome = await h.publish()

        let entry = try XCTUnwrap(outcome.entry, "\(outcome)")
        XCTAssertGreaterThan(gate.reads, 0)
        try await h.publisher.remove(contentID: entry.contentID)
        assertEqual(try await h.listed(), [])
        let cleared = try await h.publisher.clearCatalog(of: h.sub)
        XCTAssertFalse(cleared, "an emptied catalog")
    }

    func testThePublisherReadsTheSignedInAccountsRecords() async {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        let gate = Gate()
        h.sessionRead.value = { await gate.pass() }
        _ = await h.publish()

        for (reason, token) in [("the account", h.session.value), ("signed out", nil),
                                ("another account", TestTokens.token(sub: TestTokens.owner, exp: PublisherHarness.expiry))] {
            h.session.value = token
            assertEqual(await h.publisher.publishedContentIDs(), h.publishedContentIDs, reason)
            for contentID in [CatalogFixtures.policyID, "rec-a"] {
                assertEqual(await h.publisher.isPublished(contentID: contentID), h.isPublished(contentID), reason)
            }
        }
    }

    // MARK: - The token and its account

    func testATokenOfAnotherAccountThanTheOneReadIsNoSignIn() async throws {
        let h = harness()
        try await seed(h, seq: 1, listing: ["rec-a"])
        let prepared = try await prepare(h, .remove(contentID: "rec-a"))
        let before = await h.stub.requests.count
        h.credentials.tearSub(TestTokens.owner)

        await expect(.notAuthenticated, "prepare") { _ = try await prepare(h, .remove(contentID: "rec-a")) }
        await expect(.notAuthenticated, "commit") { try await commit(h, prepared) }
        await expect(.notAuthenticated, "live") { _ = try await h.service.readLiveCatalog() }
        await expect(.notAuthenticated, "audience") { _ = try await h.service.storedAudience() }
        await expect(.notAuthenticated, "exists") { _ = try await h.service.hasCatalog() }
        await expect(.notAuthenticated, "remove all") { _ = try await h.service.removeAll() }

        let after = await h.stub.requests.count
        XCTAssertEqual(after, before, "nothing is asked with a token of one account for another")
        XCTAssertFalse(prepared.isSpent)
    }

    private func attestationRequests(_ h: Harness) async -> [CatalogStub.Request] {
        await h.identity.requests.filter { $0.path == "/passkeys/credential-attestation" }
    }

    func testTheAttestationIsAskedForWithTheTokenOfAfterThePrompt() async throws {
        let h = harness()
        let renewed = TestTokens.token(sub: sub, exp: 1_792_371_723 + 7200)
        let credentials = h.credentials
        h.fake.whileOpen = { credentials.token = renewed }

        _ = try await prepare(h, .list(publication("rec-a")))

        assertEqual(await attestationRequests(h).map { $0.headers["X-Auth-Token"] }, [renewed])
    }

    func testAnotherAccountSigningInDuringThePromptEndsThePrepare() async throws {
        let h = harness()
        let credentials = h.credentials
        h.fake.whileOpen = { credentials.sub = TestTokens.owner }

        await expect(.notAuthenticated) { _ = try await prepare(h, .list(publication("rec-a"))) }

        assertEqual(await attestationRequests(h).count, 0, "none asked for with the other account's token")
        assertEqual(await v2Puts(h).count, 0)
    }

    func testASecondSignatureInACommitIsSentWithTheTokenOfAfterItsPrompt() async throws {
        let h = harness()
        let prepared = try await prepare(h, .list(publication("rec-a")))
        try await seed(h, seq: 5, listing: ["rec-b"])
        let renewed = TestTokens.token(sub: sub, exp: 1_792_371_723 + 7200)
        let credentials = h.credentials
        h.fake.whileOpen = { credentials.token = renewed }

        try await commit(h, prepared)

        XCTAssertEqual(h.fake.prompts.count, 2)
        assertEqual(await v2Puts(h).map { $0.headers["Authorization"] }, ["Bearer \(renewed)"])
    }

    // MARK: - After a push

    private let renewed = TestTokens.token(sub: TestTokens.sub, exp: PublisherHarness.expiry + 3600)
    private let anotherAccounts = TestTokens.token(sub: TestTokens.owner, exp: PublisherHarness.expiry)

    /// A publisher whose session becomes `token` while its archive is pushed. Its node records owners.
    private func pushing(then token: String?, result: Result<String, any Error> = .success(PublisherHarness.hash)) async
        -> PublisherHarness {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        await h.node.setPushResult(result)
        let session = h.session
        await h.node.onPush { session.value = token }
        return h
    }

    /// The node's requests that carry a token, as `METHOD /path token`, after the publish session.
    private func tokensAfterThePush(_ h: PublisherHarness) async -> [String] {
        let requests = await h.stub.requests
        let session = requests.firstIndex { $0.path == "/publish/sessions" } ?? requests.endIndex
        return requests[session...].dropFirst().compactMap { request in
            request.headers["Authorization"].map { "\(request.line) \($0.dropFirst("Bearer ".count))" }
        }
    }

    func testWhatFollowsAPushCarriesTheTokenOfThen() async throws {
        let h = await pushing(then: renewed)

        let outcome = await h.publish()

        XCTAssertNotNil(outcome.entry, "\(outcome)")
        let sent = await tokensAfterThePush(h)
        XCTAssertEqual(sent, [
            "GET /publish/recordings/\(PublisherHarness.hash) \(renewed)",
            "GET /v2/catalogs/\(sub) \(renewed)", "PUT /v2/catalogs/\(sub) \(renewed)",
        ])
        XCTAssertEqual(h.deviceToken.calls, [PublisherHarness.validToken, renewed, renewed], "and a device token for it")
    }

    func testAFailedPushIsAskedAboutWithTheTokenOfThen() async throws {
        let h = await pushing(then: renewed, result: .failure(URLError(.networkConnectionLost)))

        let outcome = await h.publish()

        XCTAssertEqual(outcome.beforeCommit, .notAccepted, "\(outcome)")
        let sent = await tokensAfterThePush(h)
        XCTAssertEqual(sent, ["GET /publish/recordings/\(PublisherHarness.hash) \(renewed)"])
        XCTAssertEqual(h.deviceToken.calls.last, renewed)
    }

    func testAnotherSessionAfterThePushSavesNothingAndKeepsTheUpdate() async throws {
        for (reason, token) in [("another account's", anotherAccounts), ("none", nil), ("not a token", "not-a-cwt")] {
            let h = await pushing(then: token)
            let uploaded = Slot<[UnlistedPublication]>([])

            let outcome = await h.publish(onUploaded: { value in uploaded.change { $0.append(value) } })

            let failure = try XCTUnwrap(outcome.atCommit, "\(reason): \(outcome)")
            XCTAssertEqual(failure.error, .notSignedIn, reason)
            assertEqual(await tokensAfterThePush(h), [], "\(reason): nothing is asked with another session")
            assertEqual(await h.puts().count, 0, reason)
            XCTAssertEqual(uploaded.value.map(\.account), [sub], "\(reason): the archive is on the node")
            XCTAssertEqual(failure.unlisted, uploaded.value.first, reason)

            // Signed in again, the kept update goes with no second prompt.
            h.session.value = renewed
            let entry = try await h.publisher.commit(try XCTUnwrap(failure.prepared))
            XCTAssertEqual(entry.contentID, CatalogFixtures.policyID, reason)
            XCTAssertEqual(h.passkey.prompts.count, 1, reason)
        }
    }

    func testAFailedPushUnderAnotherSessionIsNoSignIn() async throws {
        let h = await pushing(then: anotherAccounts, result: .failure(URLError(.networkConnectionLost)))

        let outcome = await h.publish()

        XCTAssertEqual(outcome.beforeCommit, .notSignedIn, "\(outcome)")
        assertEqual(await tokensAfterThePush(h), [])
    }

    func testASessionThatChangesWhileTheArchiveIsConfirmedSavesNothing() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        let (session, other) = (h.session, anotherAccounts)
        h.wire.before { request in
            if request.url?.path.hasPrefix("/blobs/") == true { session.value = other }
        }

        let outcome = await h.publish()

        let failure = try XCTUnwrap(outcome.atCommit, "\(outcome)")
        XCTAssertEqual(failure.error, .notSignedIn)
        XCTAssertNotNil(failure.prepared)
        assertEqual(await tokensAfterThePush(h), [])
    }
}

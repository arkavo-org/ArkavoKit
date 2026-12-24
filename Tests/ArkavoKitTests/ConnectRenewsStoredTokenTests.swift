import AuthenticationServices
import CryptoKit
import XCTest
@testable import ArkavoSocial

/// `connect`'s stored-session path renews the stored token through this app's passkey session instead of
/// presenting one that has expired, and once more when the server answers the handshake with a 401. The
/// token is removed, and the passkey sign-in runs, only for a 401 no renewal mended or a 403. A renewal that
/// gets no answer keeps the token, starts no sign-in, and throws `ArkavoError.serverUnreachable`.
@MainActor
final class ConnectRenewsStoredTokenTests: XCTestCase {
    static let now: UInt32 = 1_790_000_000
    static let alice = DeletionHarness.account.uuidString.lowercased()
    static let bob = DeletionHarness.otherAccount.uuidString.lowercased()
    /// Alice's token, an hour old.
    static let expired = TestCWT.token(sub: alice, cti: [1], exp: now - 1)
    /// Alice's token with most of its hour left.
    static let fresh = TestCWT.token(sub: alice, cti: [2], exp: now + 3_000)
    /// What a renewal of alice's session returns.
    static let renewed = TestCWT.token(sub: alice, cti: [3], exp: now + 3_600)
    static let bobToken = TestCWT.token(sub: bob, cti: [4], exp: now + 3_600)

    static let renewal: ScriptedHTTP.Outcome = .status(200, """
    {"token":"\(renewed)","expiresAt":\(now + 3_600),"credential":"2.c2Vjb25k","sessionExpiresAt":\(now + 86_400)}
    """)
    static let sessionEnded: ScriptedHTTP.Outcome = .status(401, #"{"error":"session_ended","reason":"expired"}"#)
    static let signInOptions: ScriptedHTTP.Outcome = .status(200, #"{"publicKey":{"challenge":"c2lnbi1pbg","rpId":"identity.example.test"}}"#)
    static func handshake(_ status: Int) -> WebSocketHandshakeAnswer {
        WebSocketHandshakeAnswer(status: status, underlying: URLError(.badServerResponse))
    }

    let client = makeTestClient()
    let store = FakeCredentialStore()
    let sessionStore = InMemorySessionStore()
    let clock = TestClock(Date(timeIntervalSince1970: TimeInterval(ConnectRenewsStoredTokenTests.now)))
    /// The token each socket was opened with, in order.
    var presented: [String] = []
    /// What each socket open does: nil succeeds, an error fails it.
    var socketOutcomes: [Error?] = []
    /// Every identity request, as "METHOD /path".
    var requests: [String] = []
    /// identity's answers to the renewals, in order.
    var renewals = ScriptedHTTP([])
    /// Runs when a renewal is sent, before it is answered.
    var whileRenewing: (@MainActor () -> Void)?

    override func setUp() async throws {
        client.credentialStore = store
        client.credentialReporter = RecordingReporter()
        client.passkeySessions = PasskeySessions(store: sessionStore, keys: SoftwareSessionKeys(), now: clock.read)
        client.openSocket = { [unowned self] token, _ in
            presented.append(token)
            if !socketOutcomes.isEmpty, let error = socketOutcomes.removeFirst() { throw error }
            client.currentState = .connected
        }
        // A sign-in that would run gets its options, and its sheet is cancelled.
        client.assertionProvider = { _ in throw ASAuthorizationError(.canceled) }
        client.httpData = { [unowned self] request in
            let name = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
            requests.append(name)
            switch name {
            case "POST /session/refresh":
                whileRenewing?()
                return try await renewals.perform(request)
            case "GET /authenticate":
                return try await ScriptedHTTP([Self.signInOptions]).perform(request)
            default:
                throw URLError(.resourceUnavailable)
            }
        }
    }

    /// The shared token and handle, as a sign-in left them.
    func storeSession(_ token: String) {
        store.token = token
        store.handle = "alice"
    }

    /// This app's passkey session, of `account`, with a software device key.
    func installPasskeySession(account: String = ConnectRenewsStoredTokenTests.alice) {
        sessionStore.record = PasskeySessionRecord(
            sessionId: "0f0e0d0c-0b0a-8908-8706-050403020100",
            credential: "1.Zmlyc3Q",
            deviceKey: P256.Signing.PrivateKey().rawRepresentation,
            account: account
        )
    }

    func expectUnreachable(_ note: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let handle = try await client.connect()
            XCTFail("expected serverUnreachable, got \(handle) \(note)", file: file, line: line)
        } catch ArkavoError.serverUnreachable {
            XCTAssertEqual(client.currentState, .error(ArkavoError.serverUnreachable), note, file: file, line: line)
        } catch {
            XCTFail("wrong error: \(error) \(note)", file: file, line: line)
        }
    }

    /// The sign-in ran as far as its sheet, which these tests cancel.
    func expectCancelledSheet(_ note: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let handle = try await client.connect()
            XCTFail("expected the cancelled sheet, got \(handle) \(note)", file: file, line: line)
        } catch let error as ASAuthorizationError where error.code == .canceled {
            // expected
        } catch {
            XCTFail("wrong error: \(error) \(note)", file: file, line: line)
        }
    }

    // MARK: - Before the handshake

    func testAnExpiredTokenIsRenewedAndItsRenewalPresented() async throws {
        storeSession(Self.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.renewal])

        let handle = try await client.connect()

        XCTAssertEqual(handle, "alice")
        XCTAssertEqual(presented, [Self.renewed], "the expired token is never presented")
        XCTAssertEqual(store.token, Self.renewed, "the renewal replaces the stored token")
        XCTAssertEqual(client.connectedToken, Self.renewed)
        XCTAssertEqual(requests, ["POST /session/refresh"], "no sign-in starts")
        XCTAssertEqual(client.currentState, .connected)
        XCTAssertEqual(sessionStore.record?.credential, "2.c2Vjb25k", "the session keeps its rotated credential")
    }

    /// The margin: a token with a minute or less left is renewed, one with more is presented.
    func testATokenWithinAMinuteOfExpiryIsRenewed() async throws {
        for (left, renews) in [(0, true), (60, true), (61, false)] {
            let token = TestCWT.token(sub: Self.alice, cti: [9], exp: Self.now + UInt32(left))
            storeSession(token)
            installPasskeySession()
            renewals = ScriptedHTTP([Self.renewal])
            presented = []
            requests = []

            _ = try await client.connect()

            XCTAssertEqual(presented, [renews ? Self.renewed : token], "\(left) s left")
            XCTAssertEqual(requests, renews ? ["POST /session/refresh"] : [], "\(left) s left")
            client.tearDownConnection()
        }
    }

    /// identity's clock, where this device knows it runs apart from its own, is the one `exp` is read against.
    func testTheExpiryIsReadAgainstIdentitysClock() async throws {
        storeSession(TestCWT.token(sub: Self.alice, cti: [9], exp: Self.now + 300))
        installPasskeySession()
        client.passkeySessions.identityClockOffset = 600
        renewals = ScriptedHTTP([Self.renewal])

        _ = try await client.connect()

        XCTAssertEqual(presented, [Self.renewed])
    }

    func testAFreshTokenIsPresentedWithNoRenewal() async throws {
        storeSession(Self.fresh)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.renewal])

        let handle = try await client.connect()

        XCTAssertEqual(handle, "alice")
        XCTAssertEqual(presented, [Self.fresh])
        XCTAssertEqual(requests, [], "no renewal and no sign-in")
        XCTAssertEqual(store.token, Self.fresh)
        XCTAssertEqual(sessionStore.record?.credential, "1.Zmlyc3Q", "the session's credential is not spent")
    }

    /// identity refuses the renewal: the stored token is presented as before this change, the server
    /// refuses it, and it is removed for the sign-in. The 401 asks for no second renewal.
    func testAnExpiredTokenWhoseRenewalIsRefusedIsPresentedThenRemoved() async {
        storeSession(Self.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.sessionEnded])
        socketOutcomes = [Self.handshake(401)]

        await expectCancelledSheet()

        XCTAssertEqual(presented, [Self.expired])
        XCTAssertEqual(requests, ["POST /session/refresh", "GET /authenticate"])
        XCTAssertNil(store.token)
        XCTAssertEqual(store.removals, ["token"])
    }

    /// With no passkey session, or another account's, there is nothing to renew with and nothing is sent.
    func testWithoutThisAccountsSessionTheStoredTokenIsPresented() async throws {
        for account in [nil, Self.bob] {
            let note = account == nil ? "no session" : "another account's session"
            storeSession(Self.expired)
            sessionStore.record = nil
            if let account { installPasskeySession(account: account) }
            presented = []
            requests = []

            // The server decides: here it still accepts the token.
            _ = try await client.connect()
            XCTAssertEqual(presented, [Self.expired], note)
            XCTAssertEqual(requests, [], note)
            XCTAssertEqual(store.token, Self.expired, note)
            client.tearDownConnection()

            // And here it refuses it.
            presented = []
            socketOutcomes = [Self.handshake(401)]
            await expectCancelledSheet(note)
            XCTAssertEqual(presented, [Self.expired], note)
            XCTAssertEqual(requests, ["GET /authenticate"], note)
            XCTAssertNil(store.token, note)
            XCTAssertEqual(sessionStore.record?.account, account, "\(note): the session is left as it was")
        }
    }

    /// The renewal never leaves the device, gets no answer, or identity fails: the token stays, no socket is
    /// opened, no sign-in starts, and the app is told the server could not be reached.
    func testAnExpiredTokenWhoseRenewalGetsNoAnswerIsKept() async {
        let failures: [(String, ScriptedHTTP.Outcome)] = [
            ("offline", .failure(URLError(.notConnectedToInternet))),
            ("timed out", .failure(URLError(.timedOut))),
            ("connection lost", .failure(URLError(.networkConnectionLost))),
            ("500", .status(500, "")),
            ("503", .status(503, "")),
        ]
        for (name, failure) in failures {
            storeSession(Self.expired)
            installPasskeySession()
            renewals = ScriptedHTTP([failure])
            presented = []
            requests = []

            await expectUnreachable(name)

            XCTAssertEqual(store.token, Self.expired, name)
            XCTAssertEqual(store.handle, "alice", name)
            XCTAssertEqual(store.removals, [], name)
            XCTAssertEqual(presented, [], name)
            XCTAssertEqual(requests, ["POST /session/refresh"], name)
        }
    }

    /// Offline at one launch and online at the next: the same stored token is renewed then.
    func testAnOfflineRenewalIsTriedAgainByTheNextConnect() async throws {
        storeSession(Self.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([.failure(URLError(.notConnectedToInternet)), Self.renewal])

        await expectUnreachable()
        let handle = try await client.connect()

        XCTAssertEqual(handle, "alice")
        XCTAssertEqual(presented, [Self.renewed])
        XCTAssertEqual(requests, ["POST /session/refresh", "POST /session/refresh"])
        XCTAssertEqual(store.token, Self.renewed)
    }

    /// Another Arkavo app stored another account's token while the renewal was out: it is not written over.
    func testARenewalIsNotStoredOverAnotherAccountsToken() async throws {
        storeSession(Self.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.renewal])
        whileRenewing = { [unowned self] in store.token = Self.bobToken }

        _ = try await client.connect()

        XCTAssertEqual(store.token, Self.bobToken)
        XCTAssertEqual(presented, [Self.renewed])
        XCTAssertEqual(store.removals, [])
    }

    /// A renewal that cannot be stored is still presented; the stored token stays for the next connect.
    func testARenewalThatCannotBeStoredIsStillPresented() async throws {
        storeSession(Self.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.renewal])
        store.tokenSaveError = KeychainManager.KeychainError.unknown(errSecInteractionNotAllowed)

        let handle = try await client.connect()

        XCTAssertEqual(handle, "alice")
        XCTAssertEqual(presented, [Self.renewed])
        XCTAssertEqual(store.token, Self.expired)
    }

    // MARK: - After a 401

    /// The server's answer to an expired token is a 401 before the upgrade. One renewal, then the handshake again.
    func testA401IsAnsweredWithOneRenewalAndASecondHandshake() async throws {
        // One token carries no `exp`, the other reads as fresh by this device's clock.
        for token in [TestCWT.token(sub: Self.alice, cti: [1]), Self.fresh] {
            storeSession(token)
            installPasskeySession()
            renewals = ScriptedHTTP([Self.renewal])
            socketOutcomes = [Self.handshake(401), nil]
            presented = []
            requests = []

            let handle = try await client.connect()

            XCTAssertEqual(handle, "alice")
            XCTAssertEqual(presented, [token, Self.renewed])
            XCTAssertEqual(requests, ["POST /session/refresh"], "no sign-in starts")
            XCTAssertEqual(store.token, Self.renewed)
            XCTAssertEqual(store.removals, [])
            XCTAssertEqual(client.connectedToken, Self.renewed)
            XCTAssertEqual(client.currentState, .connected)
            client.tearDownConnection()
        }
    }

    /// The renewal is refused, or there is no session to renew with: the 401 stands, the token is removed
    /// and the sign-in runs.
    func testA401WithNoRenewalToBeHadRemovesTheTokenAndSignsIn() async {
        for refusedByIdentity in [true, false] {
            let note = refusedByIdentity ? "renewal refused" : "no session"
            storeSession(Self.fresh)
            sessionStore.record = nil
            if refusedByIdentity { installPasskeySession() }
            renewals = ScriptedHTTP([Self.sessionEnded])
            socketOutcomes = [Self.handshake(401)]
            presented = []
            requests = []
            let removalsBefore = store.removals.count

            await expectCancelledSheet(note)

            XCTAssertEqual(presented, [Self.fresh], note)
            XCTAssertEqual(requests, (refusedByIdentity ? ["POST /session/refresh"] : []) + ["GET /authenticate"], note)
            XCTAssertNil(store.token, note)
            XCTAssertEqual(store.removals.count, removalsBefore + 1, note)
        }
    }

    /// The renewed token is refused too: it is removed, with no second renewal, and the sign-in runs.
    func testA401ForTheRenewedTokenRemovesItAndSignsIn() async {
        storeSession(Self.fresh)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.renewal, Self.renewal])
        socketOutcomes = [Self.handshake(401), Self.handshake(401)]

        await expectCancelledSheet()

        XCTAssertEqual(presented, [Self.fresh, Self.renewed])
        XCTAssertEqual(requests, ["POST /session/refresh", "GET /authenticate"])
        XCTAssertNil(store.token)
    }

    /// A token renewed before the handshake and then refused is not renewed a second time.
    func testA401AfterARenewalForExpiryAsksForNoSecondRenewal() async {
        storeSession(Self.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.renewal, Self.renewal])
        socketOutcomes = [Self.handshake(401)]

        await expectCancelledSheet()

        XCTAssertEqual(presented, [Self.renewed])
        XCTAssertEqual(requests, ["POST /session/refresh", "GET /authenticate"])
        XCTAssertNil(store.token)
    }

    /// After a 401 the renewal gets no answer: nothing is removed and no sign-in starts.
    func testA401WhoseRenewalGetsNoAnswerKeepsTheToken() async {
        let failures: [(String, ScriptedHTTP.Outcome)] = [
            ("offline", .failure(URLError(.notConnectedToInternet))),
            ("timed out", .failure(URLError(.timedOut))),
            ("500", .status(500, "")),
        ]
        for (name, failure) in failures {
            storeSession(Self.fresh)
            installPasskeySession()
            renewals = ScriptedHTTP([failure])
            socketOutcomes = [Self.handshake(401)]
            presented = []
            requests = []

            await expectUnreachable(name)

            XCTAssertEqual(store.token, Self.fresh, name)
            XCTAssertEqual(store.removals, [], name)
            XCTAssertEqual(presented, [Self.fresh], name)
            XCTAssertEqual(requests, ["POST /session/refresh"], name)
        }
    }

    /// A 403 refuses a token that is still valid, so no renewal is tried: the token is removed and the sign-in runs.
    func testA403IsNotRenewed() async {
        storeSession(Self.fresh)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.renewal])
        socketOutcomes = [Self.handshake(403)]

        await expectCancelledSheet()

        XCTAssertEqual(presented, [Self.fresh])
        XCTAssertEqual(requests, ["GET /authenticate"])
        XCTAssertNil(store.token)
        XCTAssertEqual(sessionStore.record?.credential, "1.Zmlyc3Q")
    }

    /// Any failure that is not the server's refusal keeps the token and asks for no renewal.
    func testAFailureThatIsNoRefusalAsksForNoRenewalAndKeepsTheToken() async {
        let failures: [Error] = [
            URLError(.notConnectedToInternet),
            URLError(.timedOut),
            URLError(.cannotConnectToHost),
            Self.handshake(500),
            Self.handshake(503),
            Self.handshake(400),
            ArkavoError.connectionFailed("Connection timeout"),
        ]
        for failure in failures {
            storeSession(Self.fresh)
            installPasskeySession()
            renewals = ScriptedHTTP([Self.renewal])
            socketOutcomes = [failure]
            presented = []
            requests = []

            await expectUnreachable("\(failure)")

            XCTAssertEqual(store.token, Self.fresh, "\(failure)")
            XCTAssertEqual(store.removals, [], "\(failure)")
            XCTAssertEqual(presented, [Self.fresh], "\(failure)")
            XCTAssertEqual(requests, [], "\(failure)")
        }
    }

    /// The second handshake fails for the network's reasons: the renewed token is kept for the next connect.
    func testAfterARenewalANetworkFailureKeepsTheRenewedToken() async {
        storeSession(Self.fresh)
        installPasskeySession()
        renewals = ScriptedHTTP([Self.renewal])
        socketOutcomes = [Self.handshake(401), URLError(.networkConnectionLost)]

        await expectUnreachable()

        XCTAssertEqual(presented, [Self.fresh, Self.renewed])
        XCTAssertEqual(store.token, Self.renewed)
        XCTAssertEqual(requests, ["POST /session/refresh"])
    }
}

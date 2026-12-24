import AuthenticationServices
import CryptoKit
import XCTest
@testable import ArkavoSocial

/// `connectSession(account:)` returns `connect(account:)`'s handle with how the session it connected on came
/// about: the session already on this device as it was, a renewal of the stored token made without the
/// passkey, or a passkey ceremony run in that call. A connect that throws reports none.
@MainActor
final class ConnectSessionOriginTests: XCTestCase {
    typealias Renewals = ConnectRenewsStoredTokenTests

    /// What a passkey sign-in in these tests returns for alice.
    static let signedIn = TestCWT.token(sub: Renewals.alice, cti: [7], exp: Renewals.now + 3_600)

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
    /// Whether the passkey sheet answers; it is cancelled otherwise.
    var sheetAnswers = false

    override func setUp() async throws {
        client.credentialStore = store
        client.credentialReporter = RecordingReporter()
        client.passkeySessions = PasskeySessions(store: sessionStore, keys: SoftwareSessionKeys(), now: clock.read)
        client.openSocket = { [unowned self] token, _ in
            presented.append(token)
            if !socketOutcomes.isEmpty, let error = socketOutcomes.removeFirst() { throw error }
            client.currentState = .connected
        }
        client.assertionProvider = { [unowned self] _ in
            guard sheetAnswers else { throw ASAuthorizationError(.canceled) }
            return PasskeyAssertion(
                credentialID: Data([1]), rawClientDataJSON: Data("{}".utf8), rawAuthenticatorData: Data([0]),
                signature: Data([1]), userID: DeletionHarness.userHandle(of: DeletionHarness.account)
            )
        }
        client.httpData = { [unowned self] request in
            let name = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
            requests.append(name)
            switch name {
            case "POST /session/refresh":
                return try await renewals.perform(request)
            case "GET /authenticate":
                return try await ScriptedHTTP([Renewals.signInOptions]).perform(request)
            case "POST /authenticate":
                return try await ScriptedHTTP([.status(200, #"{"token":"\#(Self.signedIn)","handle":"alice"}"#)]).perform(request)
            case "POST /session":
                // The sign-in's token opens no session here; the sign-in goes on without one.
                return try await ScriptedHTTP([.status(401, #"{"error":"passkey_assertion_required"}"#)]).perform(request)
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

    /// This app's passkey session, of alice, with a software device key.
    func installPasskeySession() {
        sessionStore.record = PasskeySessionRecord(
            sessionId: "0f0e0d0c-0b0a-8908-8706-050403020100",
            credential: "1.Zmlyc3Q",
            deviceKey: P256.Signing.PrivateKey().rawRepresentation,
            account: Renewals.alice
        )
    }

    // MARK: - The session already on this device

    func testAStoredTokenPresentedAsItWasIsStored() async throws {
        storeSession(Renewals.fresh)
        installPasskeySession()

        let session = try await client.connectSession()

        XCTAssertEqual(session, ConnectedSession(handle: "alice", origin: .stored))
        XCTAssertEqual(presented, [Renewals.fresh])
        XCTAssertEqual(requests, [], "nothing was minted")
    }

    /// An expired token with no session to renew it with is presented as it is; the server decides.
    func testAnExpiredTokenNothingRenewsIsStored() async throws {
        storeSession(Renewals.expired)

        let session = try await client.connectSession()

        XCTAssertEqual(session.origin, .stored)
        XCTAssertEqual(presented, [Renewals.expired])
        XCTAssertEqual(store.token, Renewals.expired)
    }

    func testAClientThatIsAlreadyConnectedIsStored() async throws {
        storeSession(Renewals.fresh)
        _ = try await client.connectSession()

        let again = try await client.connectSession()

        XCTAssertEqual(again, ConnectedSession(handle: "alice", origin: .stored))
        XCTAssertEqual(presented, [Renewals.fresh], "the live socket is kept")
    }

    /// The app renewed the token itself while connected: this connect minted nothing.
    func testAConnectedClientWhoseTokenTheAppRenewedIsStored() async throws {
        storeSession(Renewals.fresh)
        _ = try await client.connectSession()
        store.token = Renewals.renewed

        let again = try await client.connectSession()

        XCTAssertEqual(again.origin, .stored)
        XCTAssertEqual(presented, [Renewals.fresh])
    }

    // MARK: - A renewal

    func testATokenRenewedBeforeTheHandshakeIsARenewal() async throws {
        storeSession(Renewals.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Renewals.renewal])

        let session = try await client.connectSession()

        XCTAssertEqual(session, ConnectedSession(handle: "alice", origin: .renewal))
        XCTAssertEqual(presented, [Renewals.renewed])
        XCTAssertEqual(store.token, Renewals.renewed)
        XCTAssertEqual(requests, ["POST /session/refresh"], "no sign-in ran")
    }

    func testATokenRenewedAfterA401IsARenewal() async throws {
        storeSession(Renewals.fresh)
        installPasskeySession()
        renewals = ScriptedHTTP([Renewals.renewal])
        socketOutcomes = [Renewals.handshake(401), nil]

        let session = try await client.connectSession()

        XCTAssertEqual(session, ConnectedSession(handle: "alice", origin: .renewal))
        XCTAssertEqual(presented, [Renewals.fresh, Renewals.renewed])
        XCTAssertEqual(requests, ["POST /session/refresh"], "no sign-in ran")
    }

    /// The renewal is what the socket presents even when it is not stored, here beside another account's token.
    func testARenewalThatIsNotStoredIsStillARenewal() async throws {
        storeSession(Renewals.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Renewals.renewal])
        client.httpData = { [unowned self, inner = client.httpData] request in
            if request.url?.path == "/session/refresh" { store.token = Renewals.bobToken }
            return try await inner(request)
        }

        let session = try await client.connectSession()

        XCTAssertEqual(session.origin, .renewal)
        XCTAssertEqual(presented, [Renewals.renewed])
        XCTAssertEqual(store.token, Renewals.bobToken)
    }

    // MARK: - A passkey ceremony

    func testASignInWithNoStoredSessionIsAPasskeyCeremony() async throws {
        sheetAnswers = true

        let session = try await client.connectSession()

        XCTAssertEqual(session, ConnectedSession(handle: "alice", origin: .passkeyCeremony))
        XCTAssertEqual(presented, [Self.signedIn])
        XCTAssertEqual(store.token, Self.signedIn)
        XCTAssertEqual(requests, ["GET /authenticate", "POST /authenticate", "POST /session"])
    }

    /// A 403 is not renewed: the token is removed and the ceremony's own replaces it.
    func testASignInAfterARefusedTokenIsAPasskeyCeremony() async throws {
        storeSession(Renewals.fresh)
        installPasskeySession()
        socketOutcomes = [Renewals.handshake(403), nil]
        sheetAnswers = true

        let session = try await client.connectSession()

        XCTAssertEqual(session.origin, .passkeyCeremony)
        XCTAssertEqual(presented, [Renewals.fresh, Self.signedIn])
        XCTAssertEqual(store.token, Self.signedIn)
    }

    /// The renewal is refused too, so the ceremony runs: the session connected on is the ceremony's, not the renewal.
    func testASignInAfterARenewalTheServerRefusedIsAPasskeyCeremony() async throws {
        storeSession(Renewals.fresh)
        installPasskeySession()
        renewals = ScriptedHTTP([Renewals.renewal])
        socketOutcomes = [Renewals.handshake(401), Renewals.handshake(401), nil]
        sheetAnswers = true

        let session = try await client.connectSession()

        XCTAssertEqual(session.origin, .passkeyCeremony)
        XCTAssertEqual(presented, [Renewals.fresh, Renewals.renewed, Self.signedIn])
        XCTAssertEqual(store.token, Self.signedIn)
    }

    // MARK: - No session

    /// A connect that throws returns nothing to read an origin from.
    func testAConnectThatCannotReachTheServerReportsNoSession() async {
        storeSession(Renewals.fresh)
        socketOutcomes = [URLError(.notConnectedToInternet)]

        do {
            let session = try await client.connectSession()
            XCTFail("expected serverUnreachable, got \(session)")
        } catch ArkavoError.serverUnreachable {
            XCTAssertEqual(store.token, Renewals.fresh)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    /// The renewal was stored before the second handshake failed: nothing is returned, and the next connect
    /// presents the renewal as the stored token it now is.
    func testAfterARenewalWhoseHandshakeFailedTheNextConnectIsStored() async throws {
        storeSession(Renewals.fresh)
        installPasskeySession()
        renewals = ScriptedHTTP([Renewals.renewal])
        socketOutcomes = [Renewals.handshake(401), URLError(.networkConnectionLost)]

        do {
            let session = try await client.connectSession()
            XCTFail("expected serverUnreachable, got \(session)")
        } catch ArkavoError.serverUnreachable {
            XCTAssertEqual(store.token, Renewals.renewed)
        } catch {
            XCTFail("wrong error: \(error)")
        }

        let session = try await client.connectSession()

        XCTAssertEqual(session.origin, .stored)
        XCTAssertEqual(presented, [Renewals.fresh, Renewals.renewed, Renewals.renewed])
    }

    func testACancelledSheetReportsNoSession() async {
        do {
            let session = try await client.connectSession()
            XCTFail("expected the cancelled sheet, got \(session)")
        } catch let error as ASAuthorizationError where error.code == .canceled {
            XCTAssertNil(store.token)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    // MARK: - connect(account:)

    /// `connect(account:)` is the same sign-in and returns the handle alone.
    func testConnectReturnsTheSameHandle() async throws {
        storeSession(Renewals.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Renewals.renewal])

        let handle = try await client.connect()

        XCTAssertEqual(handle, "alice")
        XCTAssertEqual(presented, [Renewals.renewed])
    }

    /// Each call's origin is its own: a second connect while the first one waits is refused, and what the
    /// first returns is what it did.
    func testAConnectRefusedWhileAnotherRunsDoesNotChangeTheFirstOnesOrigin() async throws {
        storeSession(Renewals.expired)
        installPasskeySession()
        renewals = ScriptedHTTP([Renewals.renewal])
        var second: Result<ConnectedSession, Error>?
        let open = client.openSocket
        client.openSocket = { [unowned self] token, isCurrent in
            // While the first connect's socket opens, a second connect is refused before it reads anything.
            do { second = .success(try await client.connectSession()) } catch { second = .failure(error) }
            try await open(token, isCurrent)
        }

        let first = try await client.connectSession()

        XCTAssertEqual(first.origin, .renewal)
        guard case let .failure(error)? = second, case ArkavoError.invalidState = error else {
            return XCTFail("the second connect should be refused as invalidState, got \(String(describing: second))")
        }
    }
}

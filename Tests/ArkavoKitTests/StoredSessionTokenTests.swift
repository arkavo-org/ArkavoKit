import AuthenticationServices
import XCTest
@testable import ArkavoSocial

/// The shared session token belongs to every Arkavo app on the device. `connect` and `disconnect()`
/// remove a stored token only while it is the one this client read or connected with, leave one that
/// doesn't fit a sign-in until the sign-in's own token replaces it, and open the socket with the token
/// the sign-in adopted.
@MainActor
final class StoredSessionTokenTests: XCTestCase {
    // With a `cti`, so a sign-in's token can open a passkey session.
    static let aliceToken = TestCWT.token(sub: DeletionHarness.account.uuidString.lowercased(), cti: [1])
    static let bobToken = TestCWT.token(sub: DeletionHarness.otherAccount.uuidString.lowercased(), cti: [2])
    /// A renewal of alice's session: the same account, another token.
    static let aliceRenewed = TestCWT.token(sub: DeletionHarness.account.uuidString.lowercased(), cti: [3])
    static let signInOptions: ScriptedHTTP.Outcome = .status(200, #"{"publicKey":{"challenge":"c2lnbi1pbg","rpId":"identity.example.test"}}"#)
    /// The server's refusal of the token presented at the socket's opening handshake.
    static let refused = WebSocketHandshakeAnswer(status: 401, underlying: URLError(.badServerResponse))
    static let sessionRefused: ScriptedHTTP.Outcome = .status(401, #"{"error":"passkey_assertion_required"}"#)
    static func signedIn(_ token: String, handle: String) -> ScriptedHTTP.Outcome {
        .status(200, #"{"token":"\#(token)","handle":"\#(handle)"}"#)
    }

    let client = makeTestClient()
    let store = FakeCredentialStore()
    /// The token each socket was opened with, in order.
    var presented: [String] = []
    /// What each socket open does: nil succeeds, an error fails it.
    var socketOutcomes: [Error?] = []
    /// Runs while a socket opens, before it answers.
    var whileOpening: (@MainActor () -> Void)?
    /// Runs when the session open after a sign-in is sent, before it is answered.
    var whileOpeningSession: (@MainActor () -> Void)?

    override func setUp() async throws {
        client.credentialStore = store
        client.credentialReporter = RecordingReporter()
        client.passkeySessions = PasskeySessions(store: InMemorySessionStore(), keys: SoftwareSessionKeys())
        client.openSocket = { [unowned self] token, _ in
            presented.append(token)
            whileOpening?()
            if !socketOutcomes.isEmpty, let error = socketOutcomes.removeFirst() { throw error }
            client.currentState = .connected
        }
        // A sign-in that would run gets its options, and its sheet is cancelled, unless a test answers it.
        client.httpData = { request in
            guard request.httpMethod == "GET", request.url?.path == "/authenticate" else { throw URLError(.resourceUnavailable) }
            return try await ScriptedHTTP([Self.signInOptions]).perform(request)
        }
        client.assertionProvider = { _ in throw ASAuthorizationError(.canceled) }
    }

    /// A sign-in whose sheet answers and whose identity reply is `token` for `handle`.
    func scriptSignIn(_ token: String, handle: String) {
        let http = ScriptedHTTP([Self.signInOptions, Self.signedIn(token, handle: handle), Self.sessionRefused])
        client.httpData = { [unowned self] request in
            if request.url?.path == "/session" { whileOpeningSession?() }
            return try await http.perform(request)
        }
        client.assertionProvider = { _ in
            PasskeyAssertion(
                credentialID: Data([1]), rawClientDataJSON: Data("{}".utf8), rawAuthenticatorData: Data([0]),
                signature: Data([1]), userID: DeletionHarness.userHandle(of: DeletionHarness.account)
            )
        }
    }

    func expectCancelledSheet(_ body: () async throws -> String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let handle = try await body()
            XCTFail("expected the cancelled sheet, got \(handle)", file: file, line: line)
        } catch let error as ASAuthorizationError where error.code == .canceled {
            // expected
        } catch {
            XCTFail("wrong error: \(error)", file: file, line: line)
        }
    }

    /// Connected as alice through the stored session.
    func connectAsAlice() async throws {
        store.token = Self.aliceToken
        store.handle = "alice"
        let handle = try await client.connect()
        XCTAssertEqual(handle, "alice")
    }

    // MARK: - connect

    func testARefusedHandshakeRemovesTheTokenOnlyWhileItIsStillTheOnePresented() async {
        // Another Arkavo app signs in as bob while the handshake runs.
        store.token = Self.aliceToken
        store.handle = "alice"
        socketOutcomes = [Self.refused]
        whileOpening = { [unowned self] in
            store.token = Self.bobToken
            store.handle = "bob"
        }

        await expectCancelledSheet { try await client.connect() }

        XCTAssertEqual(presented, [Self.aliceToken])
        XCTAssertEqual(store.token, Self.bobToken)
        XCTAssertEqual(store.removals, [])

        // Still the one presented: removed.
        store.token = Self.aliceToken
        store.handle = "alice"
        socketOutcomes = [Self.refused]
        whileOpening = nil

        await expectCancelledSheet { try await client.connect() }

        XCTAssertNil(store.token)
        XCTAssertEqual(store.removals, ["token"])

        // Renewed while the handshake ran: the refused token was the old one, so the renewal stays.
        store.token = Self.aliceToken
        store.handle = "alice"
        socketOutcomes = [Self.refused]
        whileOpening = { [unowned self] in store.token = Self.aliceRenewed }

        await expectCancelledSheet { try await client.connect() }

        XCTAssertEqual(store.token, Self.aliceRenewed)
        XCTAssertEqual(store.removals, ["token"])
    }

    func testAStoredSessionThatDoesntFitIsKeptWhenTheSheetIsCancelled() async {
        // Another account's session, when alice is asked for.
        store.token = Self.bobToken
        store.handle = "bob"
        await expectCancelledSheet { try await client.connect(account: DeletionHarness.account) }
        XCTAssertEqual(store.token, Self.bobToken)

        // A token without a handle.
        store.token = Self.aliceToken
        store.handle = nil
        await expectCancelledSheet { try await client.connect() }
        XCTAssertEqual(store.token, Self.aliceToken)

        XCTAssertEqual(store.removals, [])
        XCTAssertEqual(presented, [])
    }

    func testAConnectedSessionThatDoesntFitIsClosedAndItsTokenKept() async throws {
        try await connectAsAlice()

        await expectCancelledSheet { try await client.connect(account: DeletionHarness.otherAccount) }

        XCTAssertEqual(store.token, Self.aliceToken)
        XCTAssertEqual(store.removals, [])
        XCTAssertEqual(presented, [Self.aliceToken])
    }

    /// The socket opens with the token the sign-in adopted, so the handle returned is its account's,
    /// whatever another Arkavo app stored meanwhile (which is left as it is).
    func testTheSocketPresentsTheTokenThisSignInAdopted() async throws {
        scriptSignIn(Self.aliceToken, handle: "alice")
        whileOpeningSession = { [unowned self] in
            store.token = Self.bobToken
            store.handle = "bob"
        }

        let handle = try await client.connect()

        XCTAssertEqual(handle, "alice")
        XCTAssertEqual(presented, [Self.aliceToken])
        XCTAssertEqual(store.token, Self.bobToken)
        XCTAssertEqual(store.handle, "bob")
        XCTAssertEqual(client.connectedToken, Self.aliceToken)

        // Signing this client out leaves the other app's session.
        await client.disconnect()
        XCTAssertEqual(store.token, Self.bobToken)
        XCTAssertEqual(store.removals, [])
    }

    struct SaveFailed: Error {}

    /// A sign-in whose token can't be saved leaves the stored token and handle as they were.
    func testAFailedTokenSaveLeavesTheStoredPairAsItWas() async {
        store.token = Self.bobToken
        store.handle = "bob"
        store.tokenSaveError = SaveFailed()
        scriptSignIn(Self.aliceToken, handle: "alice")

        do {
            let handle = try await client.connect(account: DeletionHarness.account)
            XCTFail("expected the save to fail, got \(handle)")
        } catch {}

        XCTAssertEqual(store.token, Self.bobToken)
        XCTAssertEqual(store.handle, "bob")
        XCTAssertEqual(presented, [])
    }

    /// A sign-in whose handle can't be saved removes the token it wrote, so no token is left beside
    /// another sign-in's handle.
    func testAFailedHandleSaveRemovesTheTokenItWrote() async {
        store.token = Self.bobToken
        store.handle = "bob"
        store.handleSaveError = SaveFailed()
        scriptSignIn(Self.aliceToken, handle: "alice")

        do {
            let handle = try await client.connect(account: DeletionHarness.account)
            XCTFail("expected the save to fail, got \(handle)")
        } catch {}

        XCTAssertNil(store.token)
        XCTAssertEqual(store.handle, "bob")
        XCTAssertEqual(store.removals, ["token"])
        XCTAssertEqual(presented, [])
    }

    /// Connected as alice while another Arkavo app stored bob's session: the live socket isn't taken for
    /// the stored session; it is closed and the stored one is connected.
    func testAConnectedClientDoesNotTakeAnotherStoredSessionForItsOwn() async throws {
        try await connectAsAlice()
        store.token = Self.bobToken
        store.handle = "bob"

        let handle = try await client.connect()

        XCTAssertEqual(handle, "bob")
        XCTAssertEqual(presented, [Self.aliceToken, Self.bobToken])
        XCTAssertEqual(store.removals, [])
    }

    /// A renewal of the connected session keeps the socket.
    func testAConnectedClientKeepsItsSocketAcrossARenewal() async throws {
        try await connectAsAlice()
        store.token = Self.aliceRenewed

        let handle = try await client.connect()

        XCTAssertEqual(handle, "alice")
        XCTAssertEqual(presented, [Self.aliceToken])
        XCTAssertEqual(client.connectedToken, Self.aliceRenewed)
    }

    func testTokensAreOneAccountsByTheirSubject() {
        XCTAssertTrue(ArkavoClient.isSameAccount(Self.aliceToken, Self.aliceRenewed))
        XCTAssertTrue(ArkavoClient.isSameAccount(
            Self.aliceToken, TestCWT.token(sub: DeletionHarness.account.uuidString.uppercased(), cti: [4])
        ))
        XCTAssertFalse(ArkavoClient.isSameAccount(Self.aliceToken, Self.bobToken))
        // Unreadable: only the same token.
        XCTAssertTrue(ArkavoClient.isSameAccount("opaque", "opaque"))
        XCTAssertFalse(ArkavoClient.isSameAccount("opaque", "other"))
        XCTAssertFalse(ArkavoClient.isSameAccount("opaque", Self.aliceToken))
    }

    // MARK: - disconnect

    func testDisconnectRemovesARenewalOfTheConnectedSession() async throws {
        try await connectAsAlice()
        store.token = Self.aliceRenewed

        await client.disconnect()

        XCTAssertNil(store.token)
        XCTAssertEqual(store.removals, ["token"])
    }

    func testDisconnectRemovesTheStoredTokenOnlyWhileItIsTheOneThisClientConnectedWith() async throws {
        try await connectAsAlice()
        store.token = Self.bobToken
        await client.disconnect()
        XCTAssertEqual(store.token, Self.bobToken)
        XCTAssertEqual(store.removals, [])

        try await connectAsAlice()
        await client.disconnect()
        XCTAssertNil(store.token)
        XCTAssertEqual(store.removals, ["token"])
    }

    func testDisconnectWithoutAConnectionRemovesNothing() async {
        store.token = Self.aliceToken
        store.handle = "alice"

        await client.disconnect()

        XCTAssertEqual(store.token, Self.aliceToken)
        XCTAssertEqual(store.removals, [])
    }

    // MARK: - deprecated deleteAccount()

    /// The deprecated deletion removes the stored token only while it is the deleted account's.
    @available(*, deprecated)
    func testTheDeprecatedDeletionRemovesOnlyTheDeletedAccountsToken() async throws {
        for (meanwhile, kept) in [(Self.bobToken, Self.bobToken as String?), (Self.aliceRenewed, nil)] {
            store.token = Self.aliceToken
            store.handle = "alice"
            client.httpData = { [unowned self] request in
                store.token = meanwhile
                return try await ScriptedHTTP([.status(200, "{}")]).perform(request)
            }

            try await client.deleteAccount()

            XCTAssertEqual(store.token, kept)
        }
    }
}

import AuthenticationServices
import Network
import XCTest
@testable import ArkavoSocial

/// `connect`'s stored-session path: a token the server refuses (401 or 403) is removed and the passkey sign-in runs;
/// any other failure keeps the stored session, starts no sign-in, and throws `ArkavoError.serverUnreachable`.
@MainActor
final class ServerUnreachableTests: XCTestCase {
    static let aliceToken = TestCWT.token(sub: DeletionHarness.account.uuidString.lowercased(), cti: [1])
    static let signInOptions: ScriptedHTTP.Outcome = .status(200, #"{"publicKey":{"challenge":"c2lnbi1pbg","rpId":"identity.example.test"}}"#)

    let store = FakeCredentialStore()
    /// The token each socket was opened with, in order.
    var presented: [String] = []
    /// What each socket open does: nil succeeds, an error fails it.
    var socketOutcomes: [Error?] = []
    /// The identity requests a sign-in sent.
    var signInRequests: [String] = []

    /// A client on `store` whose sign-in gets its options and has its sheet cancelled. With `scripted`, its socket
    /// opens follow `socketOutcomes`; without, it opens real sockets to `websocketURL`.
    func makeClient(websocketURL: URL = URL(string: "wss://kas.example.test")!, scripted: Bool = true) -> ArkavoClient {
        let client = ArkavoClient(authURL: URL(string: "https://identity.example.test")!, websocketURL: websocketURL,
                                  relyingPartyID: "identity.example.test")
        client.passkeySessions = PasskeySessions(store: InMemorySessionStore(), keys: SoftwareSessionKeys())
        client.credentialStore = store
        client.credentialReporter = RecordingReporter()
        client.appAttester = RefusingAttester()
        client.registrationProvider = { _ in throw ASAuthorizationError(.failed) }
        client.assertionProvider = { _ in throw ASAuthorizationError(.canceled) }
        client.httpData = { [unowned self] request in
            signInRequests.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
            guard request.httpMethod == "GET", request.url?.path == "/authenticate" else { throw URLError(.resourceUnavailable) }
            return try await ScriptedHTTP([Self.signInOptions]).perform(request)
        }
        if scripted {
            client.openSocket = { [unowned self, unowned client] token, _ in
                presented.append(token)
                if !socketOutcomes.isEmpty, let error = socketOutcomes.removeFirst() { throw error }
                client.currentState = .connected
            }
        }
        return client
    }

    func storeAlicesSession() {
        store.token = Self.aliceToken
        store.handle = "alice"
    }

    func expectUnreachable(_ body: () async throws -> String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let handle = try await body()
            XCTFail("expected serverUnreachable, got \(handle)", file: file, line: line)
        } catch ArkavoError.serverUnreachable {
            // expected
        } catch {
            XCTFail("wrong error: \(error)", file: file, line: line)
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

    // MARK: - Refused

    func testARefusedSessionIsRemovedAndTheSignInRuns() async {
        for status in [401, 403] {
            storeAlicesSession()
            signInRequests = []
            let client = makeClient()
            socketOutcomes = [WebSocketHandshakeAnswer(status: status, underlying: URLError(.badServerResponse))]

            await expectCancelledSheet { try await client.connect() }

            XCTAssertNil(store.token, "\(status)")
            XCTAssertEqual(signInRequests, ["GET /authenticate"], "\(status)")
        }
        XCTAssertEqual(store.removals, ["token", "token"])
    }

    // MARK: - Kept

    /// No connection, no answer in time, an answer that isn't a refusal (a 4xx given before the token is read
    /// included), and a failure while the connection is set up.
    func testEveryOtherFailureKeepsTheSessionAndStartsNoSignIn() async {
        let failures: [(String, Error)] = [
            ("offline", URLError(.notConnectedToInternet)),
            ("no host", URLError(.cannotFindHost)),
            ("refused connection", URLError(.cannotConnectToHost)),
            ("connection lost", URLError(.networkConnectionLost)),
            ("URLSession timeout", URLError(.timedOut)),
            ("TLS", URLError(.secureConnectionFailed)),
            ("503", WebSocketHandshakeAnswer(status: 503, underlying: URLError(.badServerResponse))),
            ("500", WebSocketHandshakeAnswer(status: 500, underlying: URLError(.badServerResponse))),
            ("400", WebSocketHandshakeAnswer(status: 400, underlying: URLError(.badServerResponse))),
            ("405", WebSocketHandshakeAnswer(status: 405, underlying: URLError(.badServerResponse))),
            ("426", WebSocketHandshakeAnswer(status: 426, underlying: URLError(.badServerResponse))),
            ("the kit's timeout", ArkavoError.connectionFailed("Connection timeout")),
            ("closed while opening", ArkavoError.connectionFailed("Connection disconnected")),
            ("key exchange", ArkavoError.messageError("key exchange failed")),
        ]
        for (name, failure) in failures {
            storeAlicesSession()
            let client = makeClient()
            socketOutcomes = [failure]

            await expectUnreachable { try await client.connect() }

            XCTAssertEqual(store.token, Self.aliceToken, name)
            XCTAssertEqual(store.handle, "alice", name)
            XCTAssertEqual(client.currentState, .error(ArkavoError.serverUnreachable), name)
        }
        XCTAssertEqual(signInRequests, [])
        XCTAssertEqual(store.removals, [])
    }

    func testAnOfflineLaunchThenAnOnlineOneSignsInOnTheStoredSession() async throws {
        storeAlicesSession()
        let offline = makeClient()
        socketOutcomes = [URLError(.notConnectedToInternet)]
        await expectUnreachable { try await offline.connect() }

        // The same client, once the network is back.
        let online = try await offline.connect()
        XCTAssertEqual(online, "alice")
        XCTAssertEqual(offline.currentState, .connected)

        // The next launch: a new client on the same store.
        let relaunched = makeClient()
        let relaunch = try await relaunched.connect()
        XCTAssertEqual(relaunch, "alice")

        XCTAssertEqual(presented, [Self.aliceToken, Self.aliceToken, Self.aliceToken])
        XCTAssertEqual(signInRequests, [])
        XCTAssertEqual(store.removals, [])
    }

    func testACancelledConnectKeepsTheSessionAndStartsNoSignIn() async {
        storeAlicesSession()
        let client = makeClient()
        socketOutcomes = [CancellationError()]

        do {
            _ = try await client.connect()
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(store.token, Self.aliceToken)
        XCTAssertEqual(signInRequests, [])
    }

    /// After a sign-in, a socket that fails throws what URLSession reported, as before; `serverUnreachable` is the
    /// stored-session path's only.
    func testAfterASignInTheSocketsOwnErrorIsThrown() async {
        let client = makeClient()
        let http = ScriptedHTTP([
            Self.signInOptions,
            .status(200, #"{"token":"\#(Self.aliceToken)","handle":"alice"}"#),
            .status(401, #"{"error":"passkey_assertion_required"}"#),
        ])
        client.httpData = { request in try await http.perform(request) }
        client.assertionProvider = { _ in
            PasskeyAssertion(
                credentialID: Data([1]), rawClientDataJSON: Data("{}".utf8), rawAuthenticatorData: Data([0]),
                signature: Data([1]), userID: DeletionHarness.userHandle(of: DeletionHarness.account)
            )
        }
        socketOutcomes = [WebSocketHandshakeAnswer(status: 503, underlying: URLError(.badServerResponse))]

        do {
            _ = try await client.connect()
            XCTFail("expected the socket's error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    // MARK: - The handshake's answer

    func testAHandshakeFailureCarriesTheServersAnswer() throws {
        let url = URL(string: "wss://kas.example.test")!
        func answer(_ status: Int) -> HTTPURLResponse { HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)! }
        let reported = URLError(.badServerResponse)

        for status in [401, 403] {
            let failure = try XCTUnwrap(ArkavoClient.handshakeFailure(reported, response: answer(status)) as? WebSocketHandshakeAnswer)
            XCTAssertEqual(failure.status, status)
            XCTAssertTrue(failure.refusesSession)
            XCTAssertEqual((failure.underlying as? URLError)?.code, .badServerResponse)
        }
        for status in [400, 404, 405, 426, 429, 500, 502, 503] {
            let failure = try XCTUnwrap(ArkavoClient.handshakeFailure(reported, response: answer(status)) as? WebSocketHandshakeAnswer)
            XCTAssertFalse(failure.refusesSession, "\(status)")
        }
        // No answer, or the switch itself: the error as reported.
        XCTAssertTrue(ArkavoClient.handshakeFailure(URLError(.notConnectedToInternet), response: nil) is URLError)
        XCTAssertTrue(ArkavoClient.handshakeFailure(reported, response: answer(101)) is URLError)
        XCTAssertTrue(ArkavoClient.handshakeFailure(reported, response: URLResponse(url: url, mimeType: nil,
                                                                                    expectedContentLength: 0,
                                                                                    textEncodingName: nil)) is URLError)
    }

    // MARK: - Through a real socket

    /// The real socket against a loopback server that answers the handshake with `status`: a 401 removes the session
    /// and runs the sign-in; a 503, a 426 and a port nothing listens on keep it.
    func testARealHandshakeIsReadByItsAnswer() async throws {
        for (status, refused) in [(401, true), (503, false), (426, false)] {
            let server = try await HandshakeAnswerer.start(status: status)
            defer { server.stop() }
            storeAlicesSession()
            signInRequests = []
            let client = makeClient(websocketURL: URL(string: "ws://127.0.0.1:\(server.port)/ws")!, scripted: false)

            if refused {
                await expectCancelledSheet { try await client.connect() }
                XCTAssertNil(store.token, "\(status)")
                XCTAssertEqual(signInRequests, ["GET /authenticate"], "\(status)")
            } else {
                await expectUnreachable { try await client.connect() }
                XCTAssertEqual(store.token, Self.aliceToken, "\(status)")
                XCTAssertEqual(signInRequests, [], "\(status)")
            }
            XCTAssertGreaterThanOrEqual(server.requests, 1, "\(status)")
        }

        let closed = try await HandshakeAnswerer.start(status: 503)
        let port = closed.port
        closed.stop()
        storeAlicesSession()
        signInRequests = []
        let client = makeClient(websocketURL: URL(string: "ws://127.0.0.1:\(port)/ws")!, scripted: false)
        await expectUnreachable { try await client.connect() }
        XCTAssertEqual(store.token, Self.aliceToken)
        XCTAssertEqual(signInRequests, [])
    }
}

/// A loopback TCP listener that answers every HTTP request with `status` and closes the connection.
final class HandshakeAnswerer: @unchecked Sendable {
    private let listener: NWListener
    private let status: Int
    private let queue = DispatchQueue(label: "HandshakeAnswerer")
    private let lock = NSLock()
    private var count = 0
    private(set) var port: UInt16 = 0

    var requests: Int { lock.withLock { count } }

    private init(status: Int) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.status = status
    }

    static func start(status: Int) async throws -> HandshakeAnswerer {
        let server = try HandshakeAnswerer(status: status)
        let ready = AsyncStream<UInt16?>.makeStream()
        server.listener.stateUpdateHandler = { [listener = server.listener] state in
            switch state {
            case .ready: ready.continuation.yield(listener.port?.rawValue)
            case .failed, .cancelled: ready.continuation.yield(nil)
            default: break
            }
        }
        server.listener.newConnectionHandler = { [weak server] connection in server?.answer(connection) }
        server.listener.start(queue: server.queue)
        var iterator = ready.stream.makeAsyncIterator()
        guard let port = await iterator.next() ?? nil else { throw URLError(.cannotConnectToHost) }
        server.port = port
        return server
    }

    func stop() { listener.cancel() }

    private func answer(_ connection: NWConnection) {
        connection.start(queue: queue)
        let status = status
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] _, _, _, _ in
            self?.lock.withLock { self?.count += 1 }
            let response = "HTTP/1.1 \(status) Answer\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

import Network
import XCTest
@testable import ArkavoSocial

/// A socket the server closes normally (1000) or for a policy violation (1008) leaves the client
/// `.disconnected`, not in `.error`: the socket is torn down, waiters fail, the stored session token stays
/// and nothing reconnects. Any other close code is the socket's failure, as before.
@MainActor
final class ServerCloseTests: XCTestCase {
    static let aliceToken = TestCWT.token(sub: DeletionHarness.account.uuidString.lowercased(), cti: [1])

    let client = makeTestClient()
    let store = FakeCredentialStore(token: ServerCloseTests.aliceToken, handle: "alice")
    private let delegate = CloseRecordingDelegate()
    /// The token each socket was opened with: any entry is a reconnect nobody asked for.
    var presented: [String] = []
    /// Every identity request.
    var requests: [String] = []

    override func setUp() async throws {
        client.credentialStore = store
        client.openSocket = { [unowned self] token, _ in presented.append(token) }
        client.httpData = { [unowned self] request in
            requests.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
            throw URLError(.resourceUnavailable)
        }
    }

    /// A connected client whose socket is a task of `url`, not yet resumed.
    @discardableResult
    func installLiveSession(to url: URL = URL(string: "wss://kas.example.test")!) -> URLSessionWebSocketTask {
        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: url)
        client.session = session
        client.webSocket = socket
        client.connectedToken = Self.aliceToken
        client.currentState = .connected
        client.delegate = delegate
        delegate.reset()
        return socket
    }

    /// A message waiter parked on the client, and the task that reports how it was resumed.
    func parkMessageWaiter() async -> Task<Data, Error> {
        let waiter = Task { @MainActor [client] in
            try await withCheckedThrowingContinuation { client.messageHandlers[7] = $0 }
        }
        while client.messageHandlers.isEmpty { await Task.yield() }
        return waiter
    }

    func assertDisconnectedByTheServer(_ note: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(client.currentState, .disconnected, note, file: file, line: line)
        XCTAssertNil(client.webSocket, note, file: file, line: line)
        XCTAssertNil(client.session, note, file: file, line: line)
        XCTAssertEqual(delegate.states, [.disconnected], note, file: file, line: line)
        XCTAssertTrue(delegate.errors.isEmpty, "\(note): a close is not an error", file: file, line: line)
        XCTAssertEqual(store.token, Self.aliceToken, "\(note): the stored token stays", file: file, line: line)
        XCTAssertEqual(store.handle, "alice", note, file: file, line: line)
        XCTAssertEqual(store.removals, [], note, file: file, line: line)
        XCTAssertEqual(presented, [], "\(note): nothing reconnects", file: file, line: line)
        XCTAssertEqual(requests, [], "\(note): no renewal and no sign-in", file: file, line: line)
    }

    func testOnlyANormalClosureAndAPolicyViolationEndTheConnection() {
        XCTAssertTrue(ArkavoClient.endsConnection(.normalClosure))
        XCTAssertTrue(ArkavoClient.endsConnection(.policyViolation))
        let others: [URLSessionWebSocketTask.CloseCode] = [
            .invalid, .goingAway, .protocolError, .unsupportedData, .noStatusReceived, .abnormalClosure,
            .invalidFramePayloadData, .messageTooBig, .mandatoryExtensionMissing, .internalServerError, .tlsHandshakeFailure,
        ]
        for code in others {
            XCTAssertFalse(ArkavoClient.endsConnection(code), "\(code.rawValue)")
        }
    }

    func testACloseThatEndsTheConnectionLeavesTheClientDisconnected() async {
        for code in [URLSessionWebSocketTask.CloseCode.normalClosure, .policyViolation] {
            let socket = installLiveSession()
            let waiter = await parkMessageWaiter()

            client.handleSocketClose(code, from: socket)

            assertDisconnectedByTheServer("\(code.rawValue)")
            do {
                _ = try await waiter.value
                XCTFail("the waiter must fail (\(code.rawValue))")
            } catch ArkavoError.connectionFailed {
                // expected
            } catch {
                XCTFail("wrong error: \(error) (\(code.rawValue))")
            }
            XCTAssertEqual(client.connectedToken, Self.aliceToken, "the client is not signed out")
        }
    }

    func testAnyOtherCloseCodeIsLeftToTheSocketsFailure() {
        for code in [URLSessionWebSocketTask.CloseCode.goingAway, .internalServerError, .abnormalClosure, .invalid] {
            let socket = installLiveSession()

            client.handleSocketClose(code, from: socket)

            XCTAssertEqual(client.currentState, .connected, "\(code.rawValue)")
            XCTAssertTrue(client.webSocket === socket, "\(code.rawValue)")
            XCTAssertTrue(delegate.states.isEmpty, "\(code.rawValue)")
            client.tearDownConnection()
        }
    }

    func testACloseOfAReplacedSocketIsIgnored() {
        let stale = installLiveSession()
        let current = installLiveSession()

        client.handleSocketClose(.policyViolation, from: stale)

        XCTAssertEqual(client.currentState, .connected)
        XCTAssertTrue(client.webSocket === current)
        XCTAssertTrue(delegate.states.isEmpty)
        stale.cancel()
    }

    // MARK: - Through a real socket

    /// A loopback server closes the socket once it is open. The pending receive fails, as it does for any
    /// lost connection; with close code 1000 or 1008 that leaves `.disconnected`, with another code `.error`.
    func testARealSocketsFailedReceiveIsReadByItsCloseCode() async throws {
        for (code, endsConnection) in [(UInt16(1008), true), (1000, true), (1011, false)] {
            let server = try await ClosingWebSocketServer.start(closeCode: code)
            defer { server.stop() }
            let socket = installLiveSession(to: URL(string: "ws://127.0.0.1:\(server.port)/ws")!)
            let handled = expectation(description: "the receive's failure was handled (\(code))")
            socket.resume()
            socket.receive { [client] result in
                Task { @MainActor in
                    await client.handleReceiveResult(result, from: socket)
                    handled.fulfill()
                }
            }
            await fulfillment(of: [handled], timeout: 10)

            XCTAssertEqual(socket.closeCode.rawValue, Int(code))
            if endsConnection {
                assertDisconnectedByTheServer("\(code)")
            } else {
                guard case .error = client.currentState else {
                    return XCTFail("close code \(code) is a failure, got \(client.currentState)")
                }
                XCTAssertEqual(delegate.errors.count, 1, "\(code)")
                XCTAssertEqual(store.token, Self.aliceToken, "\(code)")
                client.tearDownConnection()
            }
        }
    }

    /// The same close, when the socket's completion with an error is what reaches the client first.
    func testARealSocketsFailureAfterACloseIsReadByItsCloseCode() async throws {
        for (code, endsConnection) in [(UInt16(1008), true), (1000, true), (1011, false)] {
            let server = try await ClosingWebSocketServer.start(closeCode: code)
            defer { server.stop() }
            let socket = installLiveSession(to: URL(string: "ws://127.0.0.1:\(server.port)/ws")!)
            let closed = expectation(description: "the server closed the socket (\(code))")
            socket.resume()
            socket.receive { _ in closed.fulfill() }
            await fulfillment(of: [closed], timeout: 10)

            client.handleSocketState(.error(URLError(.networkConnectionLost)), from: socket)

            if endsConnection {
                assertDisconnectedByTheServer("\(code)")
            } else {
                XCTAssertEqual(client.currentState, .error(URLError(.networkConnectionLost)), "\(code)")
                client.tearDownConnection()
            }
        }
    }
}

@MainActor
private final class CloseRecordingDelegate: ArkavoClientDelegate {
    private(set) var states: [ArkavoClientState] = []
    private(set) var errors: [Error] = []

    func reset() {
        states = []
        errors = []
    }

    func clientDidChangeState(_: ArkavoClient, state: ArkavoClientState) { states.append(state) }
    func clientDidReceiveMessage(_: ArkavoClient, message _: Data) {}
    func clientDidReceiveError(_: ArkavoClient, error: Error) { errors.append(error) }
}

/// A loopback WebSocket server that accepts every connection and closes it at once with `closeCode`.
final class ClosingWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let closeCode: UInt16
    private let queue = DispatchQueue(label: "ClosingWebSocketServer")
    private(set) var port: UInt16 = 0

    private init(closeCode: UInt16) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters)
        self.closeCode = closeCode
    }

    static func start(closeCode: UInt16) async throws -> ClosingWebSocketServer {
        let server = try ClosingWebSocketServer(closeCode: closeCode)
        let ready = AsyncStream<UInt16?>.makeStream()
        server.listener.stateUpdateHandler = { [listener = server.listener] state in
            switch state {
            case .ready: ready.continuation.yield(listener.port?.rawValue)
            case .failed, .cancelled: ready.continuation.yield(nil)
            default: break
            }
        }
        server.listener.newConnectionHandler = { [weak server] connection in server?.close(connection) }
        server.listener.start(queue: server.queue)
        var iterator = ready.stream.makeAsyncIterator()
        guard let port = await iterator.next() ?? nil else { throw URLError(.cannotConnectToHost) }
        server.port = port
        return server
    }

    func stop() { listener.cancel() }

    private func close(_ connection: NWConnection) {
        let closeCode = closeCode
        connection.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            metadata.closeCode = .protocolCode(NWProtocolWebSocket.CloseCode.Defined(rawValue: closeCode) ?? .internalServerError)
            let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
            connection.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        }
        connection.start(queue: queue)
    }
}

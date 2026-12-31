import Foundation
import Synchronization
import Testing
@testable import ArkavoPublishing

@Suite struct PublishingTransportTests {
    @Test func theLogGivesTheAppEachLineAndTheSilentOneNothing() {
        let lines = Mutex<[String]>([])
        let log = PublishingLog { line in lines.withLock { $0.append("\(line)") } }
        log("one")
        log("two")
        PublishingLog.silent("three")
        #expect(lines.withLock { $0 } == ["one", "two"])
    }

    @Test func identityRequestsKeepNothingAndNeedTLS13() {
        let configuration = URLSessionConfiguration.identityEphemeral
        #expect(configuration.tlsMinimumSupportedProtocolVersion == .TLSv13)
        #expect(configuration.urlCache?.diskCapacity ?? 0 == 0)
    }

    @Test func aCancelledRequestIsACancellationInACancelledTaskAlone() async throws {
        await #expect(throws: URLError.self) {
            try await endingCancelled { throw URLError(.cancelled) }
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await endingCancelled { throw URLError(.cancelled) }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    /// Every status a redirect can have, on a session with no delegate of its own.
    @Test(arguments: [301, 302, 303, 307, 308])
    func aRedirectIsTheAnswerAndNoSecondRequestIsMade(status: Int) async throws {
        let (session, host) = RedirectingStub.session(status: status)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: try #require(URL(string: "https://\(host)/start")))
        request.setValue("token", forHTTPHeaderField: "X-Auth-Token")

        let (_, response) = try await publishingTransport(over: session).send(request, within: .small)
        #expect(response.statusCode == status)
        #expect(RedirectingStub.requested(host: host) == ["/start"])

        // The stub does redirect: a session that may follow does.
        let (following, elsewhere) = RedirectingStub.session(status: status, follows: true)
        defer { following.invalidateAndCancel() }
        let (_, followed) = try await following.data(from: try #require(URL(string: "https://\(elsewhere)/start")))
        #expect((followed as? HTTPURLResponse)?.statusCode == 200)
        #expect(RedirectingStub.requested(host: elsewhere) == ["/start", "/elsewhere"])
    }
}

/// What one request takes of an answer: the route's most bytes, and the route's longest time.
@Suite struct AnswerLimitTests {
    private let request = URLRequest(url: URL(string: "https://node.example/node")!)
    private let limit = PublishingTransport.Limit(bytes: 10_000, seconds: 7)

    /// The clock of the limits, or anything else to wait for: it runs out when the test says so.
    private final class Timer: Sendable {
        private let state = Mutex<(asked: [TimeInterval], waiting: [CheckedContinuation<Void, Never>], isOver: Bool)>(([], [], false))
        var asked: [TimeInterval] { state.withLock { $0.asked } }

        @Sendable func wait(_ seconds: TimeInterval) async {
            await withCheckedContinuation { continuation in
                let isOver = state.withLock { state in
                    state.asked.append(seconds)
                    if !state.isOver { state.waiting.append(continuation) }
                    return state.isOver
                }
                if isOver { continuation.resume() }
            }
        }

        func runOut() {
            state.withLock { state in
                defer { state.waiting = [] }
                state.isOver = true
                return state.waiting
            }.forEach { $0.resume() }
        }
    }

    @Test func anAnswerWithinTheLimitIsWhole() async throws {
        let left = Mutex(5)
        let transport = PublishingTransport.streaming { asked in
            .parts(to: asked) {
                left.withLock { left in
                    left -= 1
                    return left < 0 ? nil : Data(repeating: UInt8(left), count: 2_000)
                }
            }
        }
        let (data, response) = try await transport.send(request, within: limit)
        #expect(data.count == 10_000)
        #expect(data.first == 4 && data.last == 0)
        #expect(response.statusCode == 200)
    }

    /// A byte too many ends the read, however the answer comes: in parts without an end, whole, or announced.
    @Test func anAnswerOverTheLimitIsRefusedAndReadNoFurther() async throws {
        let read = Mutex(0)
        let endless = PublishingTransport.streaming { asked in
            .parts(to: asked) {
                read.withLock { $0 += 1 }
                return Data(count: 1_000)
            }
        }
        await #expect(throws: PublishingTransport.AnswerTooLarge.self) { try await endless.send(request, within: limit) }
        #expect(read.withLock { $0 } == 11)

        let whole = PublishingTransport { asked in
            (Data(count: 10_001), HTTPURLResponse(url: asked.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        await #expect(throws: PublishingTransport.AnswerTooLarge.self) { try await whole.send(request, within: limit) }

        let isRead = Mutex(false)
        let announced = PublishingTransport.streaming { asked in
            let head = HTTPURLResponse(url: asked.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": "10001"])!
            return PublishingTransport.Answer(response: head, body: AsyncThrowingStream {
                isRead.withLock { $0 = true }
                return nil
            })
        }
        await #expect(throws: PublishingTransport.AnswerTooLarge.self) { try await announced.send(request, within: limit) }
        #expect(!isRead.withLock { $0 })
    }

    /// A success is what its body says, so one that is cut off is no answer, whichever success it is: never an empty one.
    @Test(arguments: [200, 201, 202, 204, 206, 299])
    func aSuccessOverTheLimitIsNeverAnEmptyOne(status: Int) async throws {
        for announces in [false, true] {
            let transport = PublishingTransport.streaming { asked in
                let head = HTTPURLResponse(url: asked.url!, statusCode: status, httpVersion: nil,
                                           headerFields: announces ? ["Content-Length": "10001"] : nil)!
                return .whole(Data(count: 10_001), head)
            }
            await #expect(throws: PublishingTransport.AnswerTooLarge.self) { try await transport.send(request, within: limit) }
        }
        let fits = PublishingTransport.streaming { asked in
            .whole(Data(count: 10_000), HTTPURLResponse(url: asked.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let (data, response) = try await fits.send(request, within: limit)
        #expect(data.count == 10_000)
        #expect(response.statusCode == status)
    }

    /// A refusal is what its status says, however much comes with it: its body is let go.
    @Test(arguments: [302, 401, 403, 404, 413, 500, 503])
    func aRefusalOverTheLimitIsItsStatusWithoutABody(status: Int) async throws {
        let read = Mutex(0)
        let endless = PublishingTransport.streaming { asked in
            .parts(status, to: asked) {
                read.withLock { $0 += 1 }
                return Data(count: 1_000)
            }
        }
        let head = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                   headerFields: ["Content-Length": "10001"])!
        for transport in [endless, PublishingTransport { _ in (Data(count: 10_001), head) }] {
            let (data, response) = try await transport.send(request, within: limit)
            #expect(response.statusCode == status)
            #expect(data.isEmpty)
        }
        #expect(read.withLock { $0 } == 11)

        // One that fits is whole.
        let small = PublishingTransport.streaming { asked in
            .whole(Data("no".utf8), HTTPURLResponse(url: asked.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        #expect(try await small.send(request, within: limit).0 == Data("no".utf8))
    }

    /// `URLSession` gives its errors the request's URL. What is thrown on has the code alone.
    @Test func aConnectionsErrorHasItsCodeAlone() async throws {
        let url = try #require(URL(string: "https://node.example/v2/catalogs/account-1"))
        let given = URLError(.networkConnectionLost, userInfo: [
            NSURLErrorFailingURLErrorKey: url,
            NSUnderlyingErrorKey: NSError(domain: "inner", code: 1, userInfo: [NSURLErrorFailingURLErrorKey: url])])
        #expect("\(given)".contains("account-1"))
        let ways: [PublishingTransport] = [
            .streaming { _ in throw given },
            .streaming { _ in throw given as NSError },
            .streaming { asked in
                PublishingTransport.Answer(response: HTTPURLResponse(url: asked.url!, statusCode: 200, httpVersion: nil,
                                                                     headerFields: nil)!,
                                           body: AsyncThrowingStream { throw given })
            },
        ]
        for transport in ways {
            let error = await #expect(throws: URLError.self) { try await transport.send(request, within: limit) }
            #expect(error?.code == .networkConnectionLost)
            #expect(error?.userInfo.isEmpty == true)
            #expect(error?.failingURL == nil)
        }
    }

    /// The same from a session, whose requests have no server to reach.
    @Test func aSessionsErrorHasItsCodeAlone() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let asked = URLRequest(url: try #require(URL(string: "nowhere://node.example/v2/catalogs/account-1")))
        let raw = await #expect(throws: URLError.self) { try await session.data(for: asked) }
        #expect(raw.map { "\($0)".contains("account-1") } == true)
        let error = await #expect(throws: URLError.self) {
            try await publishingTransport(over: session).send(asked, within: limit)
        }
        #expect(error?.code == raw?.code)
        #expect(error?.userInfo.isEmpty == true)
    }

    /// Every part arrives in time, and still the whole answer has one limit.
    @Test func anAnswerThatTricklesInEndsWithItsTime() async throws {
        let timer = Timer()
        let transport = PublishingTransport.streaming(wait: { await timer.wait($0) }) { asked in
            let read = Mutex(0)
            return .parts(to: asked) {
                let count = read.withLock { read in
                    read += 1
                    return read
                }
                if count == 100 { timer.runOut() }
                await Task.yield()
                return Data(count: 1)
            }
        }
        let (request, limit) = (request, limit)
        let error = await #expect(throws: URLError.self) {
            try await ending { try await transport.send(request, within: limit) }
        }
        #expect(error?.code == .timedOut)
        #expect(timer.asked == [7])
    }

    /// One that has no head yet, from a transport that doesn't hear of a cancelled task.
    @Test func aRequestWithoutAnAnswerEndsWithItsTime() async throws {
        let timer = Timer()
        timer.runOut()
        let head = Timer()
        defer { head.runOut() }
        let transport = PublishingTransport.streaming(wait: { await timer.wait($0) }) { asked in
            await head.wait(0)
            return .parts(to: asked) { nil }
        }
        let (request, limit) = (request, limit)
        let error = await #expect(throws: URLError.self) {
            try await ending { try await transport.send(request, within: limit) }
        }
        #expect(error?.code == .timedOut)
    }

    @Test func aCancelledCallerGetsNoPartOfAnAnswer() async throws {
        let (request, limit) = (request, limit)
        let started = Timer()
        let transport = PublishingTransport.streaming { asked in
            started.runOut()
            return .stalled(to: asked)
        }
        let task = Task { try await transport.send(request, within: limit) }
        await started.wait(0)
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await ending { try await task.value } }
    }

    /// Over a session: a body without an end is let go at the limit, and so is one whose caller is cancelled.
    @Test func aSessionsRequestEndsAtTheLimitOrWithItsCaller() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndlessStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let transport = publishingTransport(over: session)
        let limit = limit

        let whole = URLRequest(url: try #require(URL(string: "https://\(UUID().uuidString.lowercased()).example/3")))
        let (data, _) = try await transport.send(whole, within: limit)
        #expect(data == Data(repeating: 0x61, count: 3 * EndlessStub.part))

        let endless = URLRequest(url: try #require(URL(string: "https://\(UUID().uuidString.lowercased()).example/endless")))
        await #expect(throws: PublishingTransport.AnswerTooLarge.self) { try await transport.send(endless, within: limit) }
        try await ending { while !EndlessStub.isStopped(endless) { try await Task.sleep(for: .milliseconds(1)) } }

        // The session delivers though nobody reads: what waits for the reader is bounded too.
        let unread = URLRequest(url: try #require(URL(string: "https://\(UUID().uuidString.lowercased()).example/endless")))
        let answer = try await transport.open(unread, limit.bytes)
        try await ending { while !EndlessStub.isStopped(unread) { try await Task.sleep(for: .milliseconds(1)) } }
        var kept = 0
        await #expect(throws: PublishingTransport.AnswerTooLarge.self) {
            for try await part in answer.body { kept += part.count }
        }
        // Less than the limit when the session joined parts and the last ones went over it together.
        #expect(kept <= limit.bytes)

        let abandoned = URLRequest(url: try #require(URL(string: "https://\(UUID().uuidString.lowercased()).example/stalled")))
        let task = Task { try await transport.send(abandoned, within: limit) }
        try await ending { while !EndlessStub.isStarted(abandoned) { try await Task.sleep(for: .milliseconds(1)) } }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await ending { try await task.value } }
        try await ending { while !EndlessStub.isStopped(abandoned) { try await Task.sleep(for: .milliseconds(1)) } }
    }
}

/// Answers 200 with as many parts as the path says, or one (`stalled`) and no end, or `endless` ones: many more than any
/// limit here, and no end. Not without number, since a protocol's client takes them all, however far behind it is.
private final class EndlessStub: URLProtocol {
    static let part = 1_000
    private static let many = 5_000
    private static let hosts = Mutex<(started: Set<String>, stopped: Set<String>)>(([], []))

    static func isStarted(_ request: URLRequest) -> Bool { hosts.withLock { $0.started.contains(request.url!.host()!) } }
    static func isStopped(_ request: URLRequest) -> Bool { hosts.withLock { $0.stopped.contains(request.url!.host()!) } }

    private let isOver = Mutex(false)

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func stopLoading() {
        isOver.withLock { $0 = true }
        _ = Self.hosts.withLock { [host = request.url!.host()!] in $0.stopped.insert(host) }
    }

    override func startLoading() {
        let url = request.url!
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        let parts = Int(url.lastPathComponent)
        send(parts ?? (url.lastPathComponent == "stalled" ? 1 : Self.many), ends: parts != nil)
        _ = Self.hosts.withLock { [host = url.host()!] in $0.started.insert(host) }
    }

    private func send(_ left: Int, ends: Bool) {
        guard !isOver.withLock({ $0 }) else { return }
        if left == 0 {
            if ends { client?.urlProtocolDidFinishLoading(self) }
            return
        }
        client?.urlProtocol(self, didLoad: Data(repeating: 0x61, count: Self.part))
        // The client is called on the thread that loads.
        nonisolated(unsafe) let stub = self
        RunLoop.current.perform { stub.send(left - 1, ends: ends) }
    }
}

/// Answers every request to one host with a redirect to `/elsewhere` there, which answers 200.
///
/// A protocol isn't told whether its redirect is followed, and has to end each way differently. One that is refused has to
/// give the 3xx itself as the answer, or the request never ends. One that is followed must not: the session then has both the
/// redirect and a complete answer, and now and then takes the 3xx for the answer.
final class RedirectingStub: URLProtocol {
    private struct Host {
        var status: Int
        var follows: Bool
        var paths: [String] = []
    }

    private static let hosts = Mutex<[String: Host]>([:])

    /// - Parameter follows: Whether the requests to the host follow the redirect.
    static func session(status: Int, follows: Bool = false) -> (session: URLSession, host: String) {
        let host = "\(UUID().uuidString.lowercased()).example"
        hosts.withLock { $0[host] = Host(status: status, follows: follows) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectingStub.self]
        return (URLSession(configuration: configuration), host)
    }

    static func requested(host: String) -> [String] { hosts.withLock { $0[host]?.paths ?? [] } }

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host(), let target = URL(string: "https://\(host)/elsewhere"),
              let answer = Self.hosts.withLock({ hosts -> Host? in
                  hosts[host]?.paths.append(url.path)
                  return hosts[host]
              }) else { return }
        let redirects = url.path != target.path
        guard let response = HTTPURLResponse(url: url, statusCode: redirects ? answer.status : 200, httpVersion: "HTTP/1.1",
                                             headerFields: redirects ? ["Location": target.absoluteString] : [:])
        else { return }
        if redirects {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            if answer.follows { return }
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

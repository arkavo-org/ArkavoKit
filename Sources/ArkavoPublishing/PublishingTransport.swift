import Foundation
import Synchronization

/// Sends one request to the publishing node, the identity service or the platform. The app passes one in for each:
/// a call that carries the session token goes out only on what the app gave. It must not follow redirects
/// (`publishingTransport(over:)` doesn't): a 3xx is an answer like any other, and no caller here takes it for a
/// success.
///
/// Every request of this module goes out on one of these, those to the KAS included. An answer's body comes in parts, and
/// this module takes no more of it than the route's own answers can have, and waits no longer than a limit for all of it,
/// however the parts trickle in.
public struct PublishingTransport: Sendable {
    /// An answer whose body is still arriving.
    public struct Answer: Sendable {
        public let response: HTTPURLResponse
        /// The body's parts in order. It ends when the body is complete, and throws when the rest can't come. It is let
        /// go when the module wants no more of it, which should end the request.
        public let body: AsyncThrowingStream<Data, any Error>

        public init(response: HTTPURLResponse, body: AsyncThrowingStream<Data, any Error>) {
            self.response = response
            self.body = body
        }
    }

    /// Sends the request, for an answer of at most `maximum` bytes.
    let open: @Sendable (_ request: URLRequest, _ maximum: Int) async throws -> Answer
    /// Sleeps for this many seconds: the clock of the limits.
    private let wait: @Sendable (TimeInterval) async throws -> Void

    private init(open: @escaping @Sendable (URLRequest, Int) async throws -> Answer,
                 wait: @escaping @Sendable (TimeInterval) async throws -> Void) {
        self.open = open
        self.wait = wait
    }

    /// A transport that ends an answer over the maximum by itself, with `AnswerTooLarge`.
    static func bounded(_ open: @escaping @Sendable (_ request: URLRequest, _ maximum: Int) async throws -> Answer) -> PublishingTransport {
        PublishingTransport(open: open, wait: { try await Task.sleep(for: .seconds($0)) })
    }

    /// - Parameter open: Sends the request and returns once the answer's head is there. It throws when there is no answer,
    ///   for a cancelled task included.
    public static func streaming(_ open: @escaping @Sendable (URLRequest) async throws -> Answer) -> PublishingTransport {
        streaming(wait: { try await Task.sleep(for: .seconds($0)) }, open)
    }

    static func streaming(wait: @escaping @Sendable (TimeInterval) async throws -> Void,
                          _ open: @escaping @Sendable (URLRequest) async throws -> Answer) -> PublishingTransport {
        PublishingTransport(open: { request, _ in try await open(request) }, wait: wait)
    }

    /// A transport that has each answer whole, such as a test's.
    public init(_ answer: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self = .streaming { request in
            let (data, response) = try await answer(request)
            return Answer(response: response, body: AsyncThrowingStream { parts in
                parts.yield(data)
                parts.finish()
            })
        }
    }

    /// The most a route's answer may be, and how long it may take from the request's start to its last byte.
    struct Limit {
        let bytes: Int
        let seconds: TimeInterval

        /// A small JSON object, or a refusal.
        static let small = Limit(bytes: 65_536, seconds: 30)
        /// One line for each passkey of an account.
        static let passkeys = Limit(bytes: 262_144, seconds: 30)
        /// The answer to a catalog's `PUT`, whose request can take a while to send: a refusal can name every entry.
        static let save = Limit(bytes: 262_144, seconds: 300)
        /// A document of a size known before.
        static func document(bytes: Int) -> Limit { Limit(bytes: bytes, seconds: 120) }
    }

    /// A success (2xx) has more bytes than the route's answers can have.
    struct AnswerTooLarge: Error {}

    /// Sends `request` and returns the whole answer, within `limit`. A refusal over the limit is its status without a
    /// body, so it reads as any other of that status. A caller that is cancelled gets `CancellationError` at once, and an
    /// answer that takes too long is `URLError.timedOut`; the request ends in both.
    ///
    /// A `URLError` has its code alone: the request's URL, which `URLSession` adds, can name the account.
    func send(_ request: URLRequest, within limit: Limit) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let first = FirstAnswer<Result<(Data, HTTPURLResponse), any Error>>()
        let work = Task {
            do {
                first.give(.success(try await read(request, atMost: limit.bytes)))
            } catch let error as URLError {
                first.give(.failure(URLError(error.code)))
            } catch {
                first.give(.failure(error))
            }
        }
        let timer = Task {
            // Sleep that is cancelled says nothing.
            guard (try? await wait(limit.seconds)) != nil else { return }
            first.give(.failure(URLError(.timedOut)))
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        return try await withTaskCancellationHandler {
            await withCheckedContinuation { first.install($0) }
        } onCancel: {
            first.give(.failure(CancellationError()))
        }.get()
    }

    private func read(_ request: URLRequest, atMost maximum: Int) async throws -> (Data, HTTPURLResponse) {
        let answer = try await open(request, maximum)
        do {
            return (try await Self.whole(answer, atMost: maximum), answer.response)
        } catch is AnswerTooLarge where !(200...299).contains(answer.response.statusCode) {
            return (Data(), answer.response)
        }
    }

    private static func whole(_ answer: Answer, atMost maximum: Int) async throws -> Data {
        // -1 when the answer doesn't say.
        guard answer.response.expectedContentLength <= Int64(maximum) else { throw AnswerTooLarge() }
        var data = Data()
        for try await part in answer.body {
            guard part.count <= maximum - data.count else { throw AnswerTooLarge() }
            data.append(part)
        }
        // A stream ends early, without an error, in a cancelled task.
        try Task.checkCancellation()
        return data
    }
}

/// The answer to a request wasn't an HTTP response.
public struct NonHTTPResponse: Error, Equatable {
    public init() {}
}

/// A transport that sends requests over `session` and follows no redirect, whatever the session's own delegate does:
/// a request that carries a token reaches only the host it was made for.
public func publishingTransport(over session: URLSession) -> PublishingTransport {
    .bounded { request, maximum in
        let task = session.dataTask(with: request)
        let reader = AnswerReader(maximum: maximum)
        task.delegate = reader
        return try await withTaskCancellationHandler {
            try await reader.open(task)
        } onCancel: {
            task.cancel()
        }
    }
}

/// Follows no redirect: the 3xx itself is the answer.
class RefuseRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Hands on one data task's answer as it comes. The session delivers whether or not anyone reads yet, so what is kept for
/// the reader is bounded here: a part that goes over the maximum isn't kept, and ends the task.
private final class AnswerReader: RefuseRedirects, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var head: CheckedContinuation<PublishingTransport.Answer, any Error>?
        var body: AsyncThrowingStream<Data, any Error>.Continuation?
        /// How many more bytes the answer may have.
        var left: Int
        /// A task cancelled before it was opened ends without a head.
        var end: (any Error)?
    }

    private let state: Mutex<State>

    init(maximum: Int) {
        state = Mutex(State(left: maximum))
    }

    func open(_ task: URLSessionDataTask) async throws -> PublishingTransport.Answer {
        try await withCheckedThrowingContinuation { continuation in
            let end = state.withLock { state in
                if state.end == nil { state.head = continuation }
                return state.end
            }
            if let end { return continuation.resume(throwing: end) }
            task.resume()
        }
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let head = state.withLock { state in
            defer { state.head = nil }
            return state.head
        }
        guard let head, let response = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            head?.resume(throwing: NonHTTPResponse())
            return
        }
        let (body, parts) = AsyncThrowingStream<Data, any Error>.makeStream()
        parts.onTermination = { end in
            if case .cancelled = end { dataTask.cancel() }
        }
        state.withLock { $0.body = parts }
        completionHandler(.allow)
        head.resume(returning: PublishingTransport.Answer(response: response, body: body))
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (body, fits) = state.withLock { state in
            let fits = data.count <= state.left
            defer {
                state.left -= data.count
                if !fits { state.body = nil }
            }
            return (state.body, fits)
        }
        if fits {
            body?.yield(data)
        } else {
            body?.finish(throwing: PublishingTransport.AnswerTooLarge())
            dataTask.cancel()
        }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let end = error ?? NonHTTPResponse()
        let (head, body) = state.withLock { state in
            defer { state = State(left: 0, end: end) }
            return (state.head, state.body)
        }
        head?.resume(throwing: end)
        body?.finish(throwing: error)
    }
}

/// Resumes one waiting caller exactly once, with the first answer given.
final class FirstAnswer<Value: Sendable>: Sendable {
    private enum State {
        case waiting(CheckedContinuation<Value, Never>?)
        case answered(Value)
    }

    private let state = Mutex(State.waiting(nil))

    /// Resumes at once when an answer came before the caller started waiting.
    func install(_ continuation: CheckedContinuation<Value, Never>) {
        let early: Value? = state.withLock { state in
            switch state {
            case .waiting:
                state = .waiting(continuation)
                return nil
            case .answered(let value):
                return value
            }
        }
        if let early { continuation.resume(returning: early) }
    }

    /// Whether this answer was the first.
    @discardableResult
    func give(_ value: Value) -> Bool {
        let (first, continuation): (Bool, CheckedContinuation<Value, Never>?) = state.withLock { state in
            guard case .waiting(let continuation) = state else { return (false, nil) }
            state = .answered(value)
            return (true, continuation)
        }
        continuation?.resume(returning: value)
        return first
    }
}

extension URLSessionConfiguration {
    /// An ephemeral configuration that refuses TLS below 1.3, for the calls to the identity service. They carry the
    /// session token.
    ///
    /// The floor applies to TLS connections only: a plain `http://127.0.0.1` request on such a session is unaffected.
    /// Every read makes a new configuration, so two sessions built from it never share a cookie jar or a cache.
    public static var identityEphemeral: URLSessionConfiguration { .ephemeral.requiringTLS13() }

    /// This configuration, changed to refuse TLS below 1.3: for every session whose requests carry the session token.
    public func requiringTLS13() -> URLSessionConfiguration {
        tlsMinimumSupportedProtocolVersion = .TLSv13
        return self
    }
}

extension URLRequest {
    /// A request that may use HTTP/3 on its first connection. URLSession falls back to HTTP/2 when the server doesn't
    /// speak it, so this is safe for any host.
    static func http3(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.assumesHTTP3Capable = true
        return request
    }

    /// `X-Entity-Token: <token>`, set with `setValue`, never `addValue`, which would comma-join it. Nil or empty
    /// leaves the request as it was.
    mutating func setDeviceToken(_ token: String?) {
        guard let token, !token.isEmpty else { return }
        setValue(token, forHTTPHeaderField: "X-Entity-Token")
    }
}

/// Whether `error` says that the task was cancelled. A cancelled `URLSession` task throws `URLError.cancelled`.
func isCancellation(_ error: any Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}

/// `work`, ending with `CancellationError` when the task was cancelled and a request of `work` says so in its own way.
func endingCancelled<Value>(_ work: () async throws -> Value) async throws -> Value {
    do {
        return try await work()
    } catch let error where Task.isCancelled && isCancellation(error) {
        throw CancellationError()
    }
}

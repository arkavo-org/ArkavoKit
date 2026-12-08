import Foundation
import Network
import XCTest
@testable import ArkavoMedia
@testable import ArkavoSocial
@testable import ArkavoStreaming

/// Library console output reports counts, status codes and non-identifying values: no `print`, `debugPrint` or
/// `NSLog` in a library target puts an account identifier, a connection parameter or a message's contents in its output,
/// and in the targets that talk to servers and peers an error goes out only as its type and code.
final class ConsoleOutputTests: XCTestCase {
    /// The command-line tools, whose output is their interface.
    static let executables: Set<String> = ["C2PASignCLI", "C2PATestCLI", "C2PAVerifyCLI", "NTDFTestCLI", "TDFFetchCLI"]
    /// The targets whose errors can carry a server's or peer's answer.
    static let networkTargets: Set<String> = ["ArkavoSocial", "ArkavoA2A", "ArkavoStreaming"]
    /// Names whose value identifies an account, a device or a connection, or is a message's contents.
    static let deniedNames: Set<String> = [
        "handle", "uri", "did", "userInfo", "body", "string", "message", "response", "payload", "jsonString", "text",
        "fallbackResponse", "intent", "name", "sourceName", "path", "filename", "streamKey", "streamName", "rtmpURL",
        "reason", "errorReason", "email", "accountName", "username", "publicID", "token", "idToken", "cwt", "password",
    ]
    /// Reviewed exceptions: (file under Sources, expression, why it identifies no one).
    static let allowed: [(file: String, expression: String, reason: String)] = [
        ("ArkavoA2A/LocalAIAgent.swift", "name", "the name of one of the agent's own tools"),
        ("ArkavoStreaming/RTMP/KASPublicKeyService.swift", "resourceLocator.body", "the KAS's configured address"),
        ("ArkavoRecorder/RecordingSession.swift", "failure.message", "a fixed caption, or a local camera error's text"),
        ("ArkavoRecorder/PersonSegmentationProcessor.swift", "message", "the throttled logger's parameter: fixed text or a Vision error"),
    ]

    static var sources: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
    }

    func testLibraryConsoleOutputCarriesNoIdentifiersOrContents() throws {
        var files = 0, calls = 0
        var refusals: [String] = []
        let manager = FileManager.default
        for target in try manager.contentsOfDirectory(atPath: Self.sources.path).sorted() where !Self.executables.contains(target) {
            let root = Self.sources.appendingPathComponent(target)
            guard let walker = manager.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                files += 1
                let file = target + url.path.dropFirst(root.path.count)
                for call in LogCallScanner.calls(in: try String(contentsOf: url, encoding: .utf8)) {
                    calls += 1
                    for expression in call.expressions {
                        if let reason = Self.refusal(of: expression, in: target),
                           !Self.allowed.contains(where: { $0.file == file && $0.expression == expression })
                        {
                            refusals.append("\(file):\(call.line): \(reason): \\(\(expression))")
                        }
                    }
                }
            }
        }
        // A wrong path must not pass by scanning nothing.
        XCTAssertGreaterThan(files, 100)
        XCTAssertGreaterThan(calls, 600)
        XCTAssertEqual(refusals, [], "print a count, a presence flag or ConsoleOutput.describe(error) instead")
    }

    /// Why `expression` may not be printed from `target`, or nil.
    static func refusal(of expression: String, in target: String) -> String? {
        let expression = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        if expression.contains(try! Regex(#"(\.count|\.isEmpty|[!=]= nil)$"#)) { return nil }
        if expression.contains(try! Regex(#"String\((decoding|data):|(^|[^A-Za-z0-9_])data\.prefix\("#)) { return "message contents" }
        if networkTargets.contains(target), expression.contains(try! Regex(#"^(error|underlyingError|errorMessage|errorMsg|lastWaitingError)([^A-Za-z0-9_]|$)"#)),
           !expression.contains(try! Regex(#"(\.code|\.rawValue|\.domain|\.errorCode)$"#))
        {
            return "an error's description"
        }
        return deniedNames.contains(subject(of: expression)) ? "an identifier or contents" : nil
    }

    /// The name an expression prints: `profile.handle` → `handle`, `text.prefix(200)` → `text`.
    static func subject(of expression: String) -> String {
        var subject = String(expression.split(separator: " ?? ", maxSplits: 1, omittingEmptySubsequences: false)[0])
        subject = subject.replacing(try! Regex(#"\.(prefix|suffix)\([^)]*\)$"#), with: "")
        subject = subject.replacing(try! Regex(#"\.(description|lowercased\(\)|uppercased\(\)|absoluteString|base58String)$"#), with: "")
        subject = subject.replacing("?", with: "").replacing("!", with: "")
        return String(subject.split(separator: ".").last ?? "")
    }

    // MARK: - The scanner and the rule

    func testTheScannerFindsEveryFormOfLogCall() {
        let source = ##"""
        // print("\(handle)") in a comment
        /* print("\(handle)") in a block */
        let s = "print(\(handle))"
        print("one \(handle)")
        print("two", body)
        debugPrint(#"three \#(streamKey)"#)
        NSLog("four %@", userInfo)
        print(
            "five",
            "\(profile.handle)"
        )
        print("""
            six \(text.prefix(5))
            """)
        print("nested \(items.map { "\($0.name)" })")
        print("escaped \\(handle) is text")
        log.print("not a call of print \(handle)")
        """##
        let calls = LogCallScanner.calls(in: source)
        XCTAssertEqual(calls.map { $0.line }, [4, 5, 6, 7, 8, 12, 15, 16])
        XCTAssertEqual(calls.map { $0.expressions }, [
            ["handle"], ["body"], ["streamKey"], ["userInfo"], ["profile.handle"], ["text.prefix(5)"],
            [#"$0.name"#, #"items.map { "\($0.name)" }"#], [],
        ])
    }

    func testTheRuleRefusesIdentifiersContentsAndErrorDescriptions() {
        for expression in ["handle", "profile.handle", "response.uri", "nsError.userInfo", "body.prefix(500)", "string",
                           "String(decoding: data, as: UTF8.self)", #"data.prefix(20).map { String(format: "%02X", $0) }"#, "self.data.prefix(8)",
                           "service.name", "UIDevice.current.name", "outputURL.path", "filename", "streamKey", "rtmpURL",
                           "text.prefix(200)", "request.path", "errorReason"] {
            XCTAssertNotNil(Self.refusal(of: expression, in: "ArkavoRecorder"), expression)
        }
        for expression in ["error", "error.localizedDescription", #"error?.localizedDescription ?? "none""#, "error.description",
                           "errorMessage", "errorMsg", #"lastWaitingError.map { "\($0)" } ?? "none""#] {
            XCTAssertNotNil(Self.refusal(of: expression, in: "ArkavoSocial"), expression)
            XCTAssertNil(Self.refusal(of: expression, in: "ArkavoRecorder"), expression)
        }
        for expression in ["data.count", "string.utf8.count", "credential.userID != nil", "httpResponse.statusCode",
                           "ConsoleOutput.describe(error)", "error.code.rawValue", "nsError.domain", "sourceID",
                           "sessionId", "UIDevice.current.model", #"URL(string: rtmpURL)?.host ?? "unknown""#] {
            XCTAssertNil(Self.refusal(of: expression, in: "ArkavoSocial"), expression)
        }
    }

    // MARK: - ConsoleOutput.describe

    enum ServerError: Error {
        case refused(String)
        case status(Int, String)
        case withCode(code: Int32, message: String)
        case plain
    }

    struct Rejection: Error { let message: String }

    enum CaptionedError: Error, CustomStringConvertible {
        case first, second
        var description: String { "secret caption" }
    }

    func testAnErrorIsDescribedByItsTypeAndCodeOnly() {
        let describers: [(String, (any Error) -> String, ((any Error)?) -> String)] = [
            ("ArkavoSocial", ArkavoSocial.ConsoleOutput.describe, ArkavoSocial.ConsoleOutput.describe),
            ("ArkavoMedia", ArkavoMedia.ConsoleOutput.describe, ArkavoMedia.ConsoleOutput.describe),
        ]
        for (copy, describe, describeOptional) in describers {
            XCTAssertEqual(describe(ServerError.refused("alice@example.com")), "ServerError.refused", copy)
            XCTAssertEqual(describe(ServerError.status(503, "live/abc")), "ServerError.status(503)", copy)
            XCTAssertEqual(describe(ServerError.withCode(code: 7, message: "body")), "ServerError.withCode(7)", copy)
            XCTAssertEqual(describe(ArkavoError.authenticationFailed("Failed to delete account: secret")),
                           "ArkavoError.authenticationFailed", copy)
            XCTAssertEqual(describe(RTMPPublisher.RTMPError.connectionFailed("live/stream-name")),
                           "RTMPError.connectionFailed", copy)
            XCTAssertEqual(describe(URLError(.notConnectedToInternet)), "NSURLErrorDomain -1009", copy)
            XCTAssertEqual(describe(NWError.posix(.ECONNREFUSED)), "NWError.posix(61)", copy)
            XCTAssertFalse(describe(Rejection(message: "secret")).contains("secret"), copy)
            XCTAssertEqual(describe(ServerError.plain), "ServerError.plain", copy)
            XCTAssertEqual(describe(CaptionedError.second), "CaptionedError 1", copy)
            XCTAssertEqual(describe(RTMPPublisher.RTMPError.notConnected), "RTMPError.notConnected", copy)
            XCTAssertEqual(describeOptional(nil), "none", copy)
            XCTAssertEqual(describeOptional(ServerError.refused("x")), "ServerError.refused", copy)
        }
    }
}

/// Finds `print`, `debugPrint` and `NSLog` calls in Swift source, skipping comments and string literals, and gives each
/// call's interpolations and its arguments that aren't plain string literals.
enum LogCallScanner {
    struct Call: Equatable {
        let line: Int
        let expressions: [String]
    }

    static func calls(in source: String) -> [Call] {
        var lexer = Lexer(Array(source.utf8))
        return lexer.calls()
    }

    private struct Lexer {
        let bytes: [UInt8]
        var index = 0
        var line = 1

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        func starts(with text: String, at position: Int) -> Bool {
            let pattern = Array(text.utf8)
            return position + pattern.count <= bytes.count && bytes[position ..< position + pattern.count].elementsEqual(pattern)
        }

        static func isIdentifier(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: "_") || byte >= 0x80 || (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains(byte) || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
        }

        /// A string literal starts here: `"`, or `#`s followed by `"`.
        func stringStarts(at position: Int) -> Bool {
            var position = position
            while position < bytes.count, bytes[position] == UInt8(ascii: "#") { position += 1 }
            return position < bytes.count && bytes[position] == UInt8(ascii: "\"")
        }

        mutating func calls() -> [Call] {
            var calls: [Call] = []
            while index < bytes.count {
                if starts(with: "//", at: index) {
                    while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
                } else if starts(with: "/*", at: index) {
                    index += 2
                    while index < bytes.count, !starts(with: "*/", at: index) {
                        if bytes[index] == UInt8(ascii: "\n") { line += 1 }
                        index += 1
                    }
                    index += 2
                } else if bytes[index] == UInt8(ascii: "\n") {
                    line += 1
                    index += 1
                } else if stringStarts(at: index) {
                    _ = skipString()
                } else if let name = ["print(", "debugPrint(", "NSLog("].first(where: { starts(with: $0, at: index) }),
                          index == 0 || !(Self.isIdentifier(bytes[index - 1]) || bytes[index - 1] == UInt8(ascii: "."))
                {
                    let start = line
                    index += name.utf8.count
                    calls.append(Call(line: start, expressions: callExpressions()))
                } else {
                    index += 1
                }
            }
            return calls
        }

        /// From just inside a call's `(` to just past its `)`: its interpolations, then its arguments that aren't plain
        /// string literals.
        mutating func callExpressions() -> [String] {
            var interpolations: [String] = []
            var arguments: [String] = []
            var current: [UInt8] = []
            var literalOnly = true
            var depth = 1
            func finishArgument() {
                let text = String(decoding: current, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let labelled = text.contains(try! Regex(#"^(separator|terminator):\s*$"#))
                if !literalOnly, !text.isEmpty, !labelled { arguments.append(text) }
                current = []
                literalOnly = true
            }
            while index < bytes.count {
                let byte = bytes[index]
                if stringStarts(at: index) {
                    interpolations += skipString()
                    continue
                }
                if byte == UInt8(ascii: "\n") { line += 1 }
                if byte == UInt8(ascii: "(") || byte == UInt8(ascii: "[") || byte == UInt8(ascii: "{") { depth += 1 }
                if byte == UInt8(ascii: ")") || byte == UInt8(ascii: "]") || byte == UInt8(ascii: "}") {
                    depth -= 1
                    if depth == 0 {
                        index += 1
                        finishArgument()
                        return interpolations + arguments
                    }
                }
                if byte == UInt8(ascii: ","), depth == 1 {
                    finishArgument()
                } else {
                    current.append(byte)
                    if !(byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\t")) { literalOnly = false }
                }
                index += 1
            }
            return interpolations + arguments
        }

        /// Skips the string literal at `index` and returns its interpolations, nested ones included.
        mutating func skipString() -> [String] {
            var hashes = 0
            while bytes[index] == UInt8(ascii: "#") {
                hashes += 1
                index += 1
            }
            let quote = starts(with: "\"\"\"", at: index) ? "\"\"\"" : "\""
            index += quote.utf8.count
            let close = quote + String(repeating: "#", count: hashes)
            let escape = "\\" + String(repeating: "#", count: hashes)
            var interpolations: [String] = []
            while index < bytes.count {
                if starts(with: close, at: index) {
                    index += close.utf8.count
                    return interpolations
                }
                if bytes[index] == UInt8(ascii: "\n") { line += 1 }
                if starts(with: escape + "(", at: index) {
                    index += escape.utf8.count + 1
                    let start = index
                    var depth = 1
                    var inner: [String] = []
                    while index < bytes.count {
                        if stringStarts(at: index) {
                            inner += skipString()
                            continue
                        }
                        let byte = bytes[index]
                        if byte == UInt8(ascii: "\n") { line += 1 }
                        if byte == UInt8(ascii: "(") { depth += 1 }
                        if byte == UInt8(ascii: ")") {
                            depth -= 1
                            if depth == 0 { break }
                        }
                        index += 1
                    }
                    let text = String(decoding: bytes[start ..< index], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    interpolations += inner + [text]
                    index += 1
                    continue
                }
                if starts(with: escape, at: index) {
                    index += escape.utf8.count + 1
                    continue
                }
                index += 1
            }
            return interpolations
        }
    }
}

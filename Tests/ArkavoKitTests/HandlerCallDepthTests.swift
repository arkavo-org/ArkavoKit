import CoreMedia
import Foundation
import XCTest
@testable import ArkavoMedia
@testable import ArkavoRecorder

/// A frame or sample handler is delivered through the same depth of calls however many times it was read. A function
/// stored directly as a lock's state is wrapped again on every `withLock`, so each read made the next delivery one
/// level deeper, until the capture queue's stack ran out after a few minutes of frames.
final class HandlerCallDepthTests: XCTestCase {
    /// Reads between the two calls. The old storage grew about 80 bytes of stack per read, so this is about 80 KB.
    private let reads = 1_000
    /// Far below that growth, and above any difference between two calls from the same frame.
    private let allowedGrowth = 4_096

    @MainActor
    func testTheCameraFrameHandlerIsCalledAtTheSameDepthAfterManyReads() {
        let camera = CameraManager()
        let depths = Depths()
        camera.onFrame = { _ in depths.record() }
        let buffer = Self.emptySampleBuffer()

        camera.onFrame?(buffer)
        for _ in 0 ..< reads { _ = camera.onFrame }
        camera.onFrame?(buffer)

        XCTAssertEqual(depths.calls, 2, "the handler must run for its depth to be measured")
        XCTAssertLessThan(depths.growth, allowedGrowth, "the frame handler is called deeper after \(reads) reads")
    }

    func testTheSystemAudioSampleHandlerIsCalledAtTheSameDepthAfterManyReads() {
        let source = ScreenAudioSource(sourceID: "screen")
        let depths = Depths()
        source.onSample = { _ in depths.record() }
        let buffer = Self.emptySampleBuffer()

        source.onSample?(buffer)
        for _ in 0 ..< reads { _ = source.onSample }
        source.onSample?(buffer)

        XCTAssertEqual(depths.calls, 2, "the handler must run for its depth to be measured")
        XCTAssertLessThan(depths.growth, allowedGrowth, "the sample handler is called deeper after \(reads) reads")
    }

    func testTheEncodedFrameHandlerIsCalledAtTheSameDepthAfterManyReads() {
        let encoder = ArkavoMedia.VideoEncoder()
        let depths = Depths()
        encoder.onFrame = { _ in depths.record() }
        let frame = EncodedVideoFrame(data: Data([0]), pts: .zero, isKeyframe: true)

        encoder.onFrame?(frame)
        for _ in 0 ..< reads { _ = encoder.onFrame }
        encoder.onFrame?(frame)

        XCTAssertEqual(depths.calls, 2, "the handler must run for its depth to be measured")
        XCTAssertLessThan(depths.growth, allowedGrowth, "the encoded-frame handler is called deeper after \(reads) reads")
    }

    /// No lock or mutex in the library holds a function as its state: not a bare one, an optional one, one in a tuple, or
    /// one behind a typealias declared in Sources. A struct field is not wrapped again, so a handler goes in a struct.
    ///
    /// The scan reads a state type written inside `<…>` on one line. An inferred state (`OSAllocatedUnfairLock(initialState:)`
    /// with no type written) and a declaration split across lines are not seen.
    func testNoLockHoldsAFunctionAsItsState() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var files: [(name: String, lines: [String])] = []
        for case let file as URL in walker where file.pathExtension == "swift" {
            files.append((file.lastPathComponent, try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")))
        }
        let aliases = Set(files.flatMap { $0.lines.compactMap(Self.functionAlias) })
        var declarations = 0
        var found: [String] = []
        for file in files {
            for (index, line) in file.lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//") else { continue }
                for state in Self.lockStateTypes(in: code) {
                    declarations += 1
                    if Self.holdsFunction(state, aliases: aliases) {
                        found.append("\(file.name):\(index + 1): \(state)")
                    }
                }
            }
        }
        XCTAssertEqual(found, [], "hold the function in a struct field instead")
        // The scan reads the tree: these fail if it stops finding the files or the declarations.
        XCTAssertGreaterThan(files.count, 100)
        XCTAssertGreaterThan(declarations, 15)
    }

    func testTheScanFindsAFunctionInEveryFormOfLockState() {
        XCTAssertEqual(Self.lockStateTypes(in: "let a = OSAllocatedUnfairLock<((Int) -> Void)?>(uncheckedState: nil)"),
                       ["((Int) -> Void)?"])
        XCTAssertEqual(Self.lockStateTypes(in: "let b = Mutex<(@Sendable (Data) -> Void)?>(nil)"),
                       ["(@Sendable (Data) -> Void)?"])
        XCTAssertEqual(Self.lockStateTypes(in: "let c = OSAllocatedUnfairLock<(task: Task<Void, Never>?, done: Bool)>(uncheckedState: (nil, false))"),
                       ["(task: Task<Void, Never>?, done: Bool)"])
        XCTAssertEqual(Self.lockStateTypes(in: "let d = OSAllocatedUnfairLock(initialState: Handler())"), [])

        XCTAssertEqual(Self.functionAlias(in: "    public typealias FrameHandler = @Sendable (Data) -> Void"), "FrameHandler")
        XCTAssertEqual(Self.functionAlias(in: "typealias Pair<T> = (T, T)"), nil)
        let aliases: Set<String> = ["FrameHandler"]
        XCTAssertTrue(Self.holdsFunction("((Int) -> Void)?", aliases: aliases))
        XCTAssertTrue(Self.holdsFunction("FrameHandler?", aliases: aliases))
        XCTAssertTrue(Self.holdsFunction("(handler: FrameHandler, count: Int)", aliases: aliases))
        XCTAssertFalse(Self.holdsFunction("FrameHandlerState", aliases: aliases))
        XCTAssertFalse(Self.holdsFunction("(task: Task<Void, Never>?, done: Bool)", aliases: aliases))
    }

    /// The name a line's `typealias` gives to a function type, or nil.
    static func functionAlias(in line: String) -> String? {
        guard let match = line.firstMatch(of: /typealias\s+([A-Za-z_][A-Za-z0-9_]*)[^=]*=(.*)/),
              match.output.2.contains("->") else { return nil }
        return String(match.output.1)
    }

    /// Whether a lock state type is, or holds at top level, a function: an arrow, or a function typealias named on its own.
    static func holdsFunction(_ state: String, aliases: Set<String>) -> Bool {
        if state.contains("->") { return true }
        let names = state.split { !($0.isLetter || $0.isNumber || $0 == "_") }
        return names.contains { aliases.contains(String($0)) }
    }

    /// The generic argument of each `OSAllocatedUnfairLock<…>` and `Mutex<…>` on a line, with nested angle brackets.
    static func lockStateTypes(in line: String) -> [String] {
        var states: [String] = []
        for name in ["OSAllocatedUnfairLock<", "Mutex<"] {
            var searchStart = line.startIndex
            while let found = line.range(of: name, range: searchStart ..< line.endIndex) {
                var depth = 1
                var index = found.upperBound
                while index < line.endIndex, depth > 0 {
                    switch line[index] {
                    case "<": depth += 1
                    case ">":
                        // `->` is an arrow, not a closing bracket.
                        if index > line.startIndex, line[line.index(before: index)] == "-" { break }
                        depth -= 1
                    default: break
                    }
                    if depth > 0 { index = line.index(after: index) }
                }
                guard index < line.endIndex else { break }
                states.append(String(line[found.upperBound ..< index]))
                searchStart = line.index(after: index)
            }
        }
        return states
    }

    private static func emptySampleBuffer() -> CMSampleBuffer {
        var buffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil,
                                          refcon: nil, formatDescription: nil, sampleCount: 0, sampleTimingEntryCount: 0,
                                          sampleTimingArray: nil, sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                          sampleBufferOut: &buffer)
        precondition(status == noErr, "CMSampleBufferCreate failed")
        return buffer!
    }
}

/// The stack address inside each handler call, first and last, and how many calls there were.
private final class Depths: @unchecked Sendable {
    private var first: Int?
    private var last: Int?
    private(set) var calls = 0

    var growth: Int { (first ?? 0) - (last ?? 0) }

    func record() {
        let address = stackAddress()
        if first == nil { first = address }
        last = address
        calls += 1
    }
}

@inline(never) private func stackAddress() -> Int {
    var marker = 0
    return withUnsafeMutablePointer(to: &marker) { Int(bitPattern: $0) }
}

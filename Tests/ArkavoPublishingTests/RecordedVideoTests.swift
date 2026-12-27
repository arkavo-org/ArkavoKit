import AVFoundation
import CryptoKit
import XCTest
@testable import ArkavoPublishing

/// The small movies of `Golden/video`, and the digests ArkavoMediaKit's `RecordingVideoDigest` wrote for them.
enum GoldenMovies {
    private static let directory = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Golden/video")

    /// 12 frames, upright, with no edit.
    static let plain = directory.appending(path: "plain.mov")

    static func url(_ name: String) -> URL { directory.appending(path: name) }

    static func digests() throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url("digests.json")))
    }

    /// A copy the test may change.
    static func copy(_ name: String, for testCase: XCTestCase) throws -> URL {
        let copy = FileManager.default.temporaryDirectory.appending(path: "movie-\(UUID().uuidString)-\(name)")
        try FileManager.default.copyItem(at: url(name), to: copy)
        testCase.addTeardownBlock { try? FileManager.default.removeItem(at: copy) }
        return copy
    }
}

final class RecordedVideoTests: XCTestCase {
    private func hex(_ digest: Data) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    private func assertUnreadable(_ url: URL, _ message: String, file: StaticString = #filePath,
                                  line: UInt = #line) async {
        do {
            _ = try await RecordedVideo.digest(of: url)
            XCTFail("\(message): digested", file: file, line: line)
        } catch {
            XCTAssertTrue(error is RecordedVideo.Unreadable, "\(message): \(error)", file: file, line: line)
        }
    }

    /// Upright, turned as a portrait recording is, and with B-frames whose first pictures an edit hides.
    func testTheDigestIsTheOneThePackagerChecks() async throws {
        let digests = try GoldenMovies.digests()
        XCTAssertEqual(Set(digests.keys), ["plain.mov", "turned.mov", "edited.mp4"])
        for (name, expected) in digests {
            let digest = try await RecordedVideo.digest(of: GoldenMovies.url(name))
            XCTAssertEqual(hex(digest), expected, name)
        }
    }

    func testAMovieThePackagerRefusesHasNone() async throws {
        await assertUnreadable(GoldenMovies.url("two-tracks.mov"), "two video tracks")
        await assertUnreadable(GoldenMovies.url("hevc.mov"), "no H.264")
        await assertUnreadable(URL(filePath: "/dev/null"), "nothing")
        await assertUnreadable(GoldenMovies.url("digests.json"), "no movie")
        // The index is at the end, so without it nothing says what the rest is.
        let cut = try GoldenMovies.copy("plain.mov", for: self)
        try Data(contentsOf: GoldenMovies.plain).dropLast(400).write(to: cut)
        await assertUnreadable(cut, "cut off")
    }

    func testOneChangedByteIsAnotherVideo() async throws {
        let url = try GoldenMovies.copy("plain.mov", for: self)
        var bytes = try Data(contentsOf: url)
        // The last byte of the media data, which the `mdat` box ends with.
        let mdat = try XCTUnwrap(bytes.range(of: Data("mdat".utf8)))
        let size = bytes[(mdat.lowerBound - 4) ..< mdat.lowerBound].reduce(0) { $0 << 8 | Int($1) }
        let end = size == 1 ? bytes[mdat.upperBound ..< mdat.upperBound + 8].reduce(0) { $0 << 8 | Int($1) } : size
        bytes[mdat.lowerBound - 4 + end - 1] ^= 1
        try bytes.write(to: url)
        let changed = try await RecordedVideo.digest(of: url)
        XCTAssertNotEqual(hex(changed), try GoldenMovies.digests()["plain.mov"])
    }

    /// The system's reader makes its samples on a thread of the cooperative pool. A digest that held one while it waited for them
    /// would never end where the others are taken, as when as many digests run at once as the pool has threads.
    func testADigestLeavesThePoolsLastThreadToTheReader() async throws {
        struct Hold: Sendable {
            var held = 0
            var isOver = false
            var tookTooLong = false
        }
        let hold = PublisherHarness.Slot(Hold())
        let others = ProcessInfo.processInfo.activeProcessorCount - 1
        // On a thread of its own, since nothing on the pool runs while the digest is stuck.
        Thread.detachNewThread {
            for _ in 0 ..< 600 where !hold.value.isOver { Thread.sleep(forTimeInterval: 0.1) }
            hold.change {
                $0.tookTooLong = !$0.isOver
                $0.isOver = true
            }
        }
        let digest = try await withThrowingTaskGroup(of: Data?.self) { group in
            for _ in 0 ..< others {
                group.addTask {
                    hold.change { $0.held += 1 }
                    while !hold.value.isOver { usleep(1_000) }
                    return nil
                }
            }
            while hold.value.held < others, !hold.value.isOver { try await Task.sleep(for: .milliseconds(1)) }
            group.addTask { try await RecordedVideo.digest(of: GoldenMovies.plain) }
            var digest: Data?
            for try await result in group {
                guard let result else { continue }
                digest = result
                hold.change { $0.isOver = true }
            }
            return try XCTUnwrap(digest)
        }
        XCTAssertFalse(hold.value.tookTooLong, "the digest waited until the pool had another thread")
        XCTAssertEqual(hex(digest), try GoldenMovies.digests()["plain.mov"])
    }

    func testACancelledReadIsACancellation() async {
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await RecordedVideo.digest(of: GoldenMovies.plain)
        }
        let result = await read.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }
}

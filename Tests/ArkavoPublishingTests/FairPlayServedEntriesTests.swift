import ArkavoMediaKit
@testable import ArkavoPublishing
import XCTest
import ZIPFoundation

/// The entries of an archive a player serves: the playlists, inits and segments, never `manifest.json`.
final class FairPlayServedEntriesTests: XCTestCase {
    private let archive = FairPlayArchive(manifest: FairPlayV2Fixtures.manifest())!
    private let videoOnly = FairPlayArchive(manifest: FairPlayV2Fixtures.manifest(components: [FairPlayV2Fixtures.video]))!
    private let v2Entries = [
        "manifest.json", "master.m3u8",
        "video.m3u8", "video-init.mp4", "video-segment0.m4s", "video-segment1.m4s",
        "audio.m3u8", "audio-init.mp4", "audio-segment0.m4s", "audio-segment1.m4s",
    ]
    private var root: URL!
    private var outputDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("served-\(UUID().uuidString)", isDirectory: true)
        outputDir = root.appendingPathComponent("fmp4-player", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    /// An archive whose every entry holds its own name as its bytes.
    private func makeArchive(_ names: [String]) throws -> URL {
        let url = root.appendingPathComponent("\(UUID().uuidString).tdf")
        let archive = try Archive(url: url, accessMode: .create)
        for name in names {
            let data = Data(name.utf8)
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position) ..< Int(position) + size)
            }
        }
        return url
    }

    // MARK: - servedEntryNames

    func testServesEverythingButTheManifest() throws {
        XCTAssertEqual(try archive.servedEntryNames(in: v2Entries), Array(v2Entries.dropFirst()))
    }

    func testVideoOnlyArchiveServesItsOwnEntries() throws {
        let entries = ["manifest.json", "master.m3u8", "video.m3u8", "video-init.mp4", "video-segment0.m4s"]
        XCTAssertEqual(try videoOnly.servedEntryNames(in: entries), Array(entries.dropFirst()))
        // ArkavoMediaKit's isServed allows every component's names; the archive serves only its own.
        for audioEntry in ["audio.m3u8", "audio-init.mp4", "audio-segment0.m4s"] {
            XCTAssertTrue(FairPlayPackage.isServed(audioEntry))
            XCTAssertThrowsError(try videoOnly.servedEntryNames(in: entries + [audioEntry]), audioEntry) { error in
                XCTAssertEqual(error as? FairPlayArchive.LayoutError, .unexpectedEntry(audioEntry))
            }
        }
    }

    func testMissingPlaylistOrInitStopsPlayback() {
        for missing in ["master.m3u8", "video.m3u8", "video-init.mp4", "audio.m3u8", "audio-init.mp4"] {
            XCTAssertThrowsError(try archive.servedEntryNames(in: v2Entries.filter { $0 != missing }), missing) { error in
                XCTAssertEqual(error as? FairPlayArchive.LayoutError, .missingEntry(missing))
            }
        }
    }

    func testUnexpectedEntriesStopPlayback() {
        let unexpected = [
            "playlist.m3u8", "init.mp4", "segment0.m4s", "video-segment01.m4s", "video-segment4093.m4s",
            "video-segment-1.m4s", "video-segment.m4s", "video-segment0.mp4", "image-segment0.m4s",
            "../video.m3u8", "dir/video-segment0.m4s", "MANIFEST.JSON",
        ]
        for name in unexpected {
            XCTAssertThrowsError(try archive.servedEntryNames(in: v2Entries + [name]), name) { error in
                XCTAssertEqual(error as? FairPlayArchive.LayoutError, .unexpectedEntry(name))
            }
        }
        XCTAssertEqual(try archive.servedEntryNames(in: v2Entries + ["video-segment4092.m4s"]).last, "video-segment4092.m4s")
    }

    // MARK: - ProtectedArchiveReader

    func testExtractEntriesWritesOnlyTheNamedEntries() throws {
        let tdf = try makeArchive(v2Entries)
        XCTAssertEqual(try ProtectedArchiveReader.entryNames(in: tdf), v2Entries)
        let served = try archive.servedEntryNames(in: ProtectedArchiveReader.entryNames(in: tdf))
        let written = try ProtectedArchiveReader.extractEntries(named: served, from: tdf, to: outputDir)

        XCTAssertEqual(written.map(\.lastPathComponent), served)
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: outputDir.path).sorted()
        XCTAssertEqual(onDisk, served.sorted())
        XCTAssertFalse(onDisk.contains("manifest.json"))
        XCTAssertEqual(try Data(contentsOf: outputDir.appendingPathComponent("audio-init.mp4")), Data("audio-init.mp4".utf8))
    }

    func testExtractEntriesRefusesBadNamesBeforeWritingAnything() throws {
        let tdf = try makeArchive(v2Entries)
        for bad in [["master.m3u8", "../escape.m3u8"], ["master.m3u8", "nested/video.m3u8"], ["master.m3u8", ".."],
                    ["master.m3u8", ""], ["master.m3u8", "absent.m4s"]] {
            XCTAssertThrowsError(try ProtectedArchiveReader.extractEntries(named: bad, from: tdf, to: outputDir), "\(bad)") { error in
                XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputDir.path), [], "\(bad)")
        }
    }
}

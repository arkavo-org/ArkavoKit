@testable import ArkavoPublishing
import ArkavoCatalog
import ArkavoMediaKit
import XCTest
import ZIPFoundation

/// An archive can come from anywhere, so its entry names are untrusted: `ProtectedArchiveReader.extractAllFiles` must
/// never write outside the output directory.
final class TDFArchiveExtractionTests: XCTestCase {
    private var root: URL!
    private var outputDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tdf-extract-\(UUID().uuidString)", isDirectory: true)
        outputDir = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    private func makeArchive(entries: [(path: String, body: String)]) throws -> URL {
        let url = root.appendingPathComponent("\(UUID().uuidString).tdf")
        let archive = try Archive(url: url, accessMode: .create)
        for (path, body) in entries {
            let data = Data(body.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return url
    }

    func testExtractsNestedEntriesUnderTheOutputDirectory() throws {
        let tdf = try makeArchive(entries: [("manifest.json", "{}"), ("segments/0.m4s", "seg")])
        let files = try ProtectedArchiveReader.extractAllFiles(from: tdf, to: outputDir)

        XCTAssertEqual(Set(files.map(\.lastPathComponent)), ["manifest.json", "0.m4s"])
        for file in files {
            XCTAssertTrue(file.standardizedFileURL.path.hasPrefix(outputDir.standardizedFileURL.path + "/"))
        }
        XCTAssertEqual(try String(contentsOf: outputDir.appendingPathComponent("segments/0.m4s"), encoding: .utf8), "seg")
    }

    func testRefusesEntriesThatClimbOutOfTheOutputDirectory() throws {
        for hostile in ["../escape.txt", "a/../../escape.txt", "../out-evil/escape.txt"] {
            let tdf = try makeArchive(entries: [("manifest.json", "{}"), (hostile, "pwned")])
            XCTAssertThrowsError(try ProtectedArchiveReader.extractAllFiles(from: tdf, to: outputDir), hostile) { error in
                guard case RecordingProtectionError.invalidTDFArchive = error else {
                    return XCTFail("\(hostile): expected invalidTDFArchive, got \(error)")
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.txt").path), hostile)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("out-evil").path), hostile)
        }
    }

    /// A folder of `/private` has two paths, and which one Foundation makes of a standardized URL depends on whether the
    /// file exists: the output folder does here, the files don't yet.
    func testExtractsToAnExistingFolderUnderPrivate() throws {
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        XCTAssertNotNil(realpath(outputDir.path, &resolved))
        let output = URL(fileURLWithPath: String(decoding: resolved.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self),
                         isDirectory: true)
        try XCTSkipUnless(output.path.hasPrefix("/private/"), "the temporary folder isn't under /private here")
        let tdf = try makeArchive(entries: [("manifest.json", "{}"), ("segments/0.m4s", "seg")])

        XCTAssertEqual(try ProtectedArchiveReader.extractAllFiles(from: tdf, to: output).map(\.path),
                       [output.path + "/manifest.json", output.path + "/segments/0.m4s"])
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("segments/0.m4s"), encoding: .utf8), "seg")
        XCTAssertEqual(try ProtectedArchiveReader.extractEntries(named: ["manifest.json"], from: tdf, to: output).map(\.path),
                       [output.path + "/manifest.json"])
    }

    // MARK: - Names

    /// Everything that reads an archive, by name.
    private func readers(of tdf: URL) -> [(name: String, run: () throws -> Void)] {
        let out = outputDir!
        return [
            ("manifest", { _ = try ProtectedArchiveReader.extractManifestData(from: tdf) }),
            ("manifest in memory", {
                _ = try ProtectedArchiveReader.extractManifestData(fromArchiveData: Data(contentsOf: tdf))
            }),
            ("format", { _ = try ProtectedArchiveReader.archiveFormat(at: tdf) }),
            ("names", { _ = try ProtectedArchiveReader.entryNames(in: tdf) }),
            ("all", { _ = try ProtectedArchiveReader.extractAllFiles(from: tdf, to: out) }),
            ("named", { _ = try ProtectedArchiveReader.extractEntries(named: ["manifest.json"], from: tdf, to: out) }),
            ("catalog manifest", { _ = try CatalogTDF.manifestJSON(ofArchiveAt: tdf) }),
            ("catalog manifest in memory", { _ = try CatalogTDF.manifestJSON(of: Data(contentsOf: tdf)) }),
        ]
    }

    private func assertNoReaderReads(_ tdf: URL, _ message: String, line: UInt = #line) throws {
        for (name, run) in readers(of: tdf) {
            XCTAssertThrowsError(try run(), "\(message): \(name)", line: line) { error in
                XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive, "\(message): \(name)", line: line)
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputDir.path), [], message, line: line)
    }

    func testAnArchiveWithTwoEntriesOfOneNameIsNotRead() throws {
        let composed = "\u{E9}.m4s", decomposed = "e\u{301}.m4s"
        let cases: [(String, [(String, String)])] = [
            ("two manifests", [("manifest.json", #"{"a":1}"#), ("manifest.json", #"{"a":2}"#)]),
            ("another case", [("manifest.json", #"{"a":1}"#), ("Manifest.JSON", #"{"a":2}"#)]),
            ("two spellings of a path", [("manifest.json", "{}"), ("a/b", "1"), ("./a//b", "2")]),
            ("an absolute one", [("manifest.json", "{}"), ("/manifest.json", "{}")]),
            ("another composition", [("manifest.json", "{}"), (composed, "1"), (decomposed, "2")]),
            ("a file and its folder", [("manifest.json", "{}"), ("a", "1"), ("A/b", "2")]),
            ("the older name beside it", [("manifest.json", #"{"a":1}"#), ("0.manifest.json", #"{"a":2}"#)]),
        ]
        for (reason, entries) in cases {
            try assertNoReaderReads(try makeArchive(entries: entries.map { (path: $0.0, body: $0.1) }), reason)
        }
        let fine = try makeArchive(entries: [("manifest.json", "{}"), ("a/b", "1"), ("a/c", "2"), ("b", "3")])
        for (name, run) in readers(of: fine) { XCTAssertNoThrow(try run(), name) }
    }

    /// A combining mark after a `/` makes one `Character` of the two, and still a file system sees a `/`.
    func testANameThatLeadsOutWithACombiningMarkIsNotRead() throws {
        for hostile in ["../\u{301}escape", "a/../\u{301}/../../escape"] {
            let tdf = try makeArchive(entries: [("manifest.json", "{}"), (hostile, "out")])
            try assertNoReaderReads(tdf, hostile)
            XCTAssertThrowsError(try ProtectedArchiveReader.extractEntries(named: [hostile], from: tdf, to: outputDir))
        }
        XCTAssertNil(CheckedArchive.components(of: "a\0b"))
        XCTAssertNil(CheckedArchive.components(of: "./"))
        XCTAssertEqual(CheckedArchive.components(of: "/a/./b"), ["a", "b"])
    }

    /// 2 + 2 × (2 + 4,093): what a package of two components has at most.
    func testAnArchiveHasAtMostTheEntriesOfTheLargestPackage() throws {
        XCTAssertEqual(CheckedArchive.maximumEntries, 2 + 2 * (2 + FairPlayPackage.maxSegmentIndex + 1))
        let names = ["manifest.json"] + (1..<CheckedArchive.maximumEntries).map { "\($0).m4s" }
        let largest = try makeArchive(entries: names.map { (path: $0, body: "") })
        XCTAssertEqual(try ProtectedArchiveReader.entryNames(in: largest).count, 8_192)
        try assertNoReaderReads(try makeArchive(entries: (names + ["one more"]).map { (path: $0, body: "") }), "one more")
    }

    // MARK: - The directory

    /// Two manifests, of which a reader that stops at the first record it can't read sees one.
    private func twoManifests() throws -> (bytes: Data, records: [Int], end: Int) {
        let url = try makeArchive(entries: [("manifest.json", #"{"a":1}"#), ("manifest.json", #"{"a":2}"#)])
        let bytes = try Data(contentsOf: url)
        let records = bytes.ranges(of: Data([0x50, 0x4B, 0x01, 0x02])).map(\.lowerBound)
        let end = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards)).lowerBound
        XCTAssertEqual(records.count, 2)
        return (bytes, records, end)
    }

    private func write(_ bytes: Data) throws -> URL {
        let url = root.appendingPathComponent("\(UUID().uuidString).tdf")
        try bytes.write(to: url)
        return url
    }

    /// The same archive with a ZIP64 end record and its locator before the end record, whose own numbers say to look there.
    private func withZIP64End(_ bytes: Data, count: UInt64, located: UInt64? = nil, small: UInt16 = .max,
                              smallLength: UInt32 = .max, smallOffset: UInt32 = .max) throws -> Data {
        let end = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards)).lowerBound
        func number<Number: FixedWidthInteger>(_ value: Number) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let start = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]))).lowerBound
        var record = Data([0x50, 0x4B, 0x06, 0x06]) + number(UInt64(44)) + number(UInt16(45)) + number(UInt16(45))
        record += number(UInt32(0)) + number(UInt32(0)) + number(count) + number(count)
        record += number(UInt64(end - start)) + number(UInt64(start))
        let locator = Data([0x50, 0x4B, 0x06, 0x07]) + number(UInt32(0)) + number(located ?? UInt64(end)) + number(UInt32(1))
        let last = Data([0x50, 0x4B, 0x05, 0x06]) + number(UInt16(0)) + number(UInt16(0)) + number(small) + number(small)
            + number(smallLength) + number(smallOffset) + number(UInt16(0))
        XCTAssertEqual(record.count, 56)
        XCTAssertEqual(locator.count, 20)
        return bytes[..<end] + record + locator + last
    }

    func testAnArchiveWithADamagedDirectoryIsNotRead() throws {
        let (bytes, records, end) = try twoManifests()
        let local = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x03, 0x04]), options: .backwards)).lowerBound
        let damages: [(name: String, make: (inout Data) -> Void)] = [
            ("the second record", { $0[records[1]] = 0 }),
            ("the first record", { $0[records[0]] = 0 }),
            ("where the second one's file is", { $0.replaceSubrange(records[1] + 42..<records[1] + 46, with: Self.littleEndian(.max - 1)) }),
            ("the second file's own header", { $0[local] = 0 }),
            ("a count too low", { $0[end + 8] = 1; $0[end + 10] = 1 }),
            ("the count alone too low", { $0[end + 10] = 1 }),
            ("a count too high", { $0[end + 8] = 3; $0[end + 10] = 3 }),
            ("no entry", { $0[end + 8] = 0; $0[end + 10] = 0 }),
            ("a directory a byte short", { $0.replaceSubrange(end + 12..<end + 16, with: Self.littleEndian(UInt32(end - records[0] - 1))) }),
            ("a directory a byte long", { $0.replaceSubrange(end + 12..<end + 16, with: Self.littleEndian(UInt32(end - records[0] + 1))) }),
            ("a directory that begins at the second record", {
                $0.replaceSubrange(end + 12..<end + 20, with: Self.littleEndian(UInt32(end - records[1])) + Self.littleEndian(UInt32(records[1])))
            }),
            ("no end record", { $0[end] = 0 }),
            ("nothing after a cut", { $0.removeSubrange((end + 21)...) }),
        ]
        for (name, make) in damages {
            var damaged = bytes
            make(&damaged)
            try assertNoReaderReads(try write(damaged), name)
        }
        try assertNoReaderReads(try write(bytes), "none: there are two manifests")
        try assertNoReaderReads(try write(Data()), "an empty file")
    }

    /// Of the directory's own size and place, one record short: ZIPFoundation reads one manifest of it.
    func testAnArchiveThatReadsAsAShorterOneIsNotRead() throws {
        var (bytes, records, end) = try twoManifests()
        bytes[records[1]] = 0
        let url = try write(bytes)
        XCTAssertEqual(Array(try Archive(url: url, accessMode: .read)).count, 1, "what is guarded against")
        XCTAssertGreaterThan(end, records[1])
        try assertNoReaderReads(url, "one of two")
    }

    /// Two whole directories, one after the other, each of one manifest. The end record names the first, and some readers take
    /// the one right before it.
    func testAnArchiveWithTwoDirectoriesIsNotRead() throws {
        let (bytes, records, end) = try twoManifests()
        let directory = bytes[records[0]..<records[1]], other = bytes[records[1]..<end]
        XCTAssertEqual(directory.count, other.count)
        var ending = bytes[end...]
        ending.replaceSubrange(end + 8..<end + 12, with: [1, 0, 1, 0])
        ending.replaceSubrange(end + 12..<end + 16, with: Self.littleEndian(UInt32(directory.count)))
        let one = bytes[..<records[0]] + directory + ending
        XCTAssertEqual(try ProtectedArchiveReader.extractManifestData(from: write(one)), Data(#"{"a":1}"#.utf8))

        let two = bytes[..<records[0]] + directory + other + ending
        XCTAssertEqual(Array(try Archive(url: write(two), accessMode: .read)).count, 1, "what is guarded against")
        try assertNoReaderReads(write(two), "two directories")
        try assertNoReaderReads(write(bytes[..<records[0]] + directory + Data([0]) + ending), "a byte between")
        // The same before a ZIP64 end record, which stands where the end record was.
        let at = records[0] + directory.count
        let gap = try withZIP64End(one, count: 1, located: UInt64(at + other.count))
        try assertNoReaderReads(write(gap[..<at] + other + gap[at...]), "two directories, ZIP64")
    }

    /// Bytes after the end record's comment, or a ZIP64 record that another reader looks for elsewhere or passes over.
    func testAnArchiveWhoseEndCanBeReadTwoWaysIsNotRead() throws {
        let bytes = try Data(contentsOf: makeArchive(entries: [("manifest.json", #"{"a":1}"#)]))
        XCTAssertNoThrow(try ProtectedArchiveReader.extractManifestData(from: write(withZIP64End(bytes, count: 1))))
        XCTAssertNoThrow(try ProtectedArchiveReader.extractManifestData(from: write(withZIP64End(bytes, count: 1, small: 1))))
        try assertNoReaderReads(write(bytes + Data([0])), "a byte after the end")
        try assertNoReaderReads(write(withZIP64End(bytes, count: 1, located: 0)), "located elsewhere")
        try assertNoReaderReads(write(withZIP64End(bytes, count: 1, small: 2)), "two counts")
        // The directory's length and place, which the two records can say alike too.
        let end = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards)).lowerBound
        let start = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]))).lowerBound
        let (length, offset) = (UInt32(end - start), UInt32(start))
        XCTAssertNoThrow(try ProtectedArchiveReader.extractManifestData(
            from: write(withZIP64End(bytes, count: 1, smallLength: length, smallOffset: offset))))
        try assertNoReaderReads(write(withZIP64End(bytes, count: 1, smallLength: length - 1)), "two lengths")
        try assertNoReaderReads(write(withZIP64End(bytes, count: 1, smallOffset: offset - 1)), "two offsets")
    }

    /// A file's own header can name it differently. The directory's name is the one that counts, everywhere.
    func testAFileHasTheNameOfTheDirectory() throws {
        var bytes = try Data(contentsOf: makeArchive(entries: [("manifest.json", #"{"a":1}"#), ("video.mp4", "12345678")]))
        let own = try XCTUnwrap(bytes.range(of: Data("video.mp4".utf8)))
        bytes.replaceSubrange(own, with: Data("other.mp4".utf8))
        let url = try write(bytes)
        XCTAssertEqual(try ProtectedArchiveReader.entryNames(in: url).sorted(), ["manifest.json", "video.mp4"])
        XCTAssertEqual(try ProtectedArchiveReader.extractAllFiles(from: url, to: outputDir).map(\.lastPathComponent).sorted(),
                       ["manifest.json", "video.mp4"])
        XCTAssertEqual(try String(contentsOf: outputDir.appendingPathComponent("video.mp4"), encoding: .utf8), "12345678")
    }

    func testAWholeDirectoryIsReadHoweverItEnds() throws {
        let bytes = try Data(contentsOf: makeArchive(entries: [("manifest.json", #"{"a":1}"#), ("video.mp4", "12345678")]))
        let end = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards)).lowerBound
        var commented = bytes
        commented.replaceSubrange((end + 20)..., with: Data([5, 0]) + Data("words".utf8))
        let large = try withZIP64End(bytes, count: 2)
        let endInside = try Data(contentsOf: makeArchive(entries: [
            ("manifest.json", "{}"), ("video.mp4", "PK\u{5}\u{6}" + String(repeating: "\0", count: 18)),
        ]))
        for (name, archive) in [("plain", bytes), ("a comment", commented), ("a ZIP64 end", large),
                                ("another end record in a file", endInside)] {
            let url = try write(archive)
            for (reader, run) in readers(of: url) { XCTAssertNoThrow(try run(), "\(name): \(reader)") }
            XCTAssertEqual(try ProtectedArchiveReader.entryNames(in: url).sorted(), ["manifest.json", "video.mp4"], name)
            for file in try FileManager.default.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: file)
            }
        }
        for count in [0, 1, 3, 8_193, UInt64(Int64.max), .max] as [UInt64] {
            try assertNoReaderReads(try write(withZIP64End(bytes, count: count)), "ZIP64, \(count) entries")
        }
    }

    // MARK: - Checksums and sizes

    /// The archive with other bytes in place of `old`, which its headers don't know of.
    private func makeArchive(_ entries: [(path: String, body: String)], replacing old: String, with new: String) throws -> URL {
        let url = try makeArchive(entries: entries)
        var bytes = try Data(contentsOf: url)
        let range = try XCTUnwrap(bytes.range(of: Data(old.utf8)))
        bytes.replaceSubrange(range, with: Data(new.utf8))
        try bytes.write(to: url)
        return url
    }

    func testAnEntryThatFailsItsChecksumIsRefused() throws {
        let manifest = try makeArchive([("manifest.json", #"{"a":1}"#)], replacing: #"{"a":1}"#, with: #"{"a":2}"#)
        for (name, run) in readers(of: manifest) where name != "names" {
            XCTAssertThrowsError(try run(), name) { XCTAssertEqual($0 as? RecordingProtectionError, .invalidTDFArchive, name) }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputDir.path), [])

        let video = try makeArchive([("manifest.json", "{}"), ("video.mp4", "12345678")], replacing: "12345678",
                                    with: "12345679")
        try assertRefused(video, limits: .recording, "a checksum")
        XCTAssertNoThrow(try ProtectedArchiveReader.extractManifestData(from: video), "the manifest is as it was")
    }

    func testAnEntryWithFewerBytesThanItDeclaresIsRefused() throws {
        let url = try makeArchive(entries: [("manifest.json", "{}"), ("video.mp4", "12345678")])
        var bytes = try Data(contentsOf: url)
        for (signature, offset) in [([0x50, 0x4B, 0x01, 0x02], 24), ([0x50, 0x4B, 0x03, 0x04], 22)] as [([UInt8], Int)] {
            let record = try XCTUnwrap(bytes.range(of: Data(signature), options: .backwards)).lowerBound
            bytes.replaceSubrange(record + offset..<record + offset + 4, with: Self.littleEndian(9))
        }
        try bytes.write(to: url)
        XCTAssertEqual(try XCTUnwrap(Archive(url: url, accessMode: .read)["video.mp4"]).uncompressedSize, 9)
        try assertRefused(url, limits: .recording, "a byte short")
    }

    func testAbsoluteEntryNameIsContainedNotRefused() throws {
        let tdf = try makeArchive(entries: [("/abs/inside.txt", "ok")])
        let files = try ProtectedArchiveReader.extractAllFiles(from: tdf, to: outputDir)

        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(files[0].standardizedFileURL.path.hasPrefix(outputDir.standardizedFileURL.path + "/"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/abs/inside.txt"))
    }

    func testWritesNothingWhenAnyEntryIsHostile() throws {
        let tdf = try makeArchive(entries: [("manifest.json", "{}"), ("../escape.txt", "pwned")])
        XCTAssertThrowsError(try ProtectedArchiveReader.extractAllFiles(from: tdf, to: outputDir))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputDir.path), [],
                       "entries are validated before any is written")
    }

    func testExtractManifestDataRefusesOversizedManifest() throws {
        let oversized = String(repeating: "a", count: ProtectedArchiveReader.maximumManifestSize + 1)
        let tdf = try makeArchive(entries: [("manifest.json", oversized)])
        XCTAssertThrowsError(try ProtectedArchiveReader.extractManifestData(from: tdf)) { error in
            guard case RecordingProtectionError.invalidTDFArchive = error else {
                return XCTFail("expected invalidTDFArchive, got \(error)")
            }
        }
    }

    // MARK: - Sizes

    /// Both ways to extract an archive's one video entry and its manifest.
    private func extractions(of tdf: URL, limits: ProtectedArchiveReader.ExtractionLimits)
        -> [(name: String, run: () throws -> [URL])] {
        let out = outputDir!
        return [
            ("all", { try ProtectedArchiveReader.extractAllFiles(from: tdf, to: out, limits: limits) }),
            ("named", { try ProtectedArchiveReader.extractEntries(named: ["manifest.json", "video.mp4"], from: tdf,
                                                                  to: out, limits: limits) }),
        ]
    }

    private func assertRefused(_ tdf: URL, limits: ProtectedArchiveReader.ExtractionLimits, _ message: String,
                               line: UInt = #line) throws {
        for (name, run) in extractions(of: tdf, limits: limits) {
            XCTAssertThrowsError(try run(), "\(message): \(name)", line: line) { error in
                XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive, "\(message): \(name)", line: line)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outputDir.path), [],
                           "\(message): \(name)", line: line)
        }
    }

    func testTheLimitsAreThoseOfARecordingsArchive() {
        let limits = ProtectedArchiveReader.ExtractionLimits.recording
        XCTAssertEqual(limits.maximum(for: "manifest.json"), 4 * 1024 * 1024)
        XCTAssertEqual(limits.maximum(for: "media/video.M3U8"), 4 * 1024 * 1024)
        XCTAssertEqual(limits.maximum(for: "video.mp4"), 4_294_967_295)
        XCTAssertEqual(limits.entry, CatalogField.maxPayloadSize)
        XCTAssertEqual(limits.total, 4_294_967_295 + 16 * 1024 * 1024)
    }

    func testEntriesOverALimitAreRefusedBeforeAnythingIsWritten() throws {
        let tdf = try makeArchive(entries: [("manifest.json", "{}"), ("video.mp4", "12345678")])
        let fits = ProtectedArchiveReader.ExtractionLimits(text: 2, entry: 8, total: 10)
        for (name, run) in extractions(of: tdf, limits: fits) {
            XCTAssertEqual(try run().map(\.lastPathComponent), ["manifest.json", "video.mp4"], name)
            for file in try FileManager.default.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: file)
            }
        }
        try assertRefused(tdf, limits: .init(text: 1, entry: 8, total: 10), "a manifest over the text limit")
        try assertRefused(tdf, limits: .init(text: 2, entry: 7, total: 10), "an entry over its limit")
        try assertRefused(tdf, limits: .init(text: 2, entry: 8, total: 9), "entries over the total")
    }

    /// The declared size is the archive's word. One that has more bytes, stored or compressed, is refused as they come,
    /// and what was already written goes.
    func testAnEntryWithMoreBytesThanItDeclaresIsRefused() throws {
        for method in [CompressionMethod.none, .deflate] {
            let url = root.appendingPathComponent("\(UUID().uuidString).tdf")
            let archive = try Archive(url: url, accessMode: .create)
            let size = 200_000
            try archive.addEntry(with: "manifest.json", type: .file, uncompressedSize: Int64(2)) { _, _ in Data("{}".utf8) }
            try archive.addEntry(with: "video.mp4", type: .file, uncompressedSize: Int64(size),
                                 compressionMethod: method) { _, count in Data(repeating: 7, count: count) }
            var bytes = try Data(contentsOf: url)
            let (declared, claimed) = (Self.littleEndian(UInt32(size)), Self.littleEndian(1000))
            // The last central directory record is the video's; its uncompressed size is 24 bytes in.
            let record = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x01, 0x02]), options: .backwards)).lowerBound
            XCTAssertEqual(bytes[record + 24..<record + 28], declared)
            bytes.replaceSubrange(record + 24..<record + 28, with: claimed)
            let local = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4B, 0x03, 0x04]), options: .backwards)).lowerBound
            XCTAssertEqual(bytes[local + 22..<local + 26], declared)
            bytes.replaceSubrange(local + 22..<local + 26, with: claimed)
            try bytes.write(to: url)
            XCTAssertEqual(try XCTUnwrap(Archive(url: url, accessMode: .read)["video.mp4"]).uncompressedSize, 1000)
            try assertRefused(url, limits: .recording, "\(method)")
        }
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}

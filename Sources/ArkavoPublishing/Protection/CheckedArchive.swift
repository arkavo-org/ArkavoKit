import Foundation
import ZIPFoundation

/// A TDF's ZIP archive whose directory has been checked, so every reader of the module reads the same entries of it: the
/// directory is whole, each file has one name, no name leaves the archive's own tree, and there is one manifest. Any
/// archive that isn't so is `RecordingProtectionError.invalidTDFArchive`, before an entry is read.
struct CheckedArchive {
    /// The most entries of an archive. A FairPlay package holds a manifest, a master playlist and, for each of its two
    /// components, a playlist, an init segment and up to 4,093 segments: 2 + 2 × (2 + 4,093). An archive of one component
    /// reaches it only after more than thirteen hours of six-second segments.
    static let maximumEntries = 8_192
    /// Upper bound on the decompressed bytes of a manifest.
    static let maximumManifestSize = 4 * 1024 * 1024
    /// The manifest's name, and the one older TDFs have. An archive with both has two manifests.
    private static let manifestNames = ["manifest.json", "0.manifest.json"]

    private let archive: Archive
    /// The file entries, in archive order.
    let files: [Entry]

    init(url: URL) throws {
        let directory: ZIPDirectory
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            directory = try ZIPDirectory(size: file.seekToEnd()) { offset, count in
                try file.seek(toOffset: offset)
                return try file.read(upToCount: count) ?? Data()
            }
        } catch {
            throw RecordingProtectionError.invalidTDFArchive
        }
        try self.init(directory) { try Archive(url: url, accessMode: .read) }
    }

    init(data: Data) throws {
        let directory: ZIPDirectory
        do {
            directory = try ZIPDirectory(size: UInt64(data.count)) { data.dropFirst(Int($0)).prefix($1) }
        } catch {
            throw RecordingProtectionError.invalidTDFArchive
        }
        try self.init(directory) { try Archive(data: data, accessMode: .read) }
    }

    private init(_ directory: ZIPDirectory, _ open: () throws -> Archive) throws {
        do { archive = try open() } catch { throw RecordingProtectionError.invalidTDFArchive }
        guard directory.entries <= Self.maximumEntries else { throw RecordingProtectionError.invalidTDFArchive }
        // The archive's sequence ends without an error at the first record it can't read.
        let entries = Array(archive)
        guard entries.count == directory.entries else { throw RecordingProtectionError.invalidTDFArchive }
        try Self.checkNames(entries)
        files = entries.filter { $0.type == .file }
        guard files.count(where: { Self.manifestNames.contains($0.path) }) <= 1 else {
            throw RecordingProtectionError.invalidTDFArchive
        }
    }

    /// Two names are one when a file system may take them for one: without regard to case or to how a character is
    /// composed. A name that is a file and another entry's folder is one too.
    private static func checkNames(_ entries: [Entry]) throws {
        var folders: Set<String> = []
        var others: Set<String> = []
        for entry in entries {
            guard let components = components(of: entry.path) else { throw RecordingProtectionError.invalidTDFArchive }
            let names = components.map {
                $0.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
                    .decomposedStringWithCanonicalMapping
            }
            for depth in 1..<names.count { folders.insert(names[..<depth].joined(separator: "/")) }
            let name = names.joined(separator: "/")
            if entry.type == .directory {
                folders.insert(name)
            } else if !others.insert(name).inserted {
                throw RecordingProtectionError.invalidTDFArchive
            }
        }
        guard folders.isDisjoint(with: others) else { throw RecordingProtectionError.invalidTDFArchive }
    }

    /// An entry name's path, relative to the archive's root: a leading `/` counts for nothing. nil for a name that is
    /// empty, names a parent folder, or holds a NUL.
    ///
    /// Split at every `/` a file system sees, so by scalar: a `Character` takes a combining mark after it along.
    static func components(of name: String) -> [String]? {
        let parts = name.unicodeScalars.split(separator: "/").map(String.init).filter { $0 != "." }
        guard !parts.isEmpty, !parts.contains(".."), !name.unicodeScalars.contains("\0") else { return nil }
        return parts
    }

    /// The file entry with exactly this name.
    func file(named name: String) -> Entry? { files.first { $0.path == name } }

    /// The bytes of the manifest.
    /// - Parameter legacy: Whether an older TDF's name counts.
    func manifest(legacy: Bool) throws -> Data {
        let names = legacy ? Self.manifestNames : [Self.manifestNames[0]]
        guard let entry = files.first(where: { names.contains($0.path) }) else {
            throw RecordingProtectionError.invalidTDFArchive
        }
        return try contents(of: entry, maximum: Self.maximumManifestSize)
    }

    /// An entry's bytes, at most `maximum` of them.
    func contents(of entry: Entry, maximum: Int) throws -> Data {
        guard entry.uncompressedSize <= maximum else { throw RecordingProtectionError.invalidTDFArchive }
        var data = Data()
        do {
            try read(entry) { data.append($0) }
        } catch {
            throw RecordingProtectionError.invalidTDFArchive
        }
        return data
    }

    /// Hands `consumer` the entry's bytes as they come. Exactly as many as the entry declares, with the checksum it
    /// declares; a byte too many ends the read before `consumer` gets it.
    func read(_ entry: Entry, consumer: (Data) throws -> Void) throws {
        var remaining = entry.uncompressedSize
        let checksum = try archive.extract(entry) { chunk in
            guard UInt64(chunk.count) <= remaining else { throw RecordingProtectionError.invalidTDFArchive }
            remaining -= UInt64(chunk.count)
            try consumer(chunk)
        }
        guard remaining == 0, checksum == entry.checksum else { throw RecordingProtectionError.invalidTDFArchive }
    }
}

/// The central directory of a ZIP archive, as its end record describes it: so many records, one after the other, that
/// fill it exactly, right before that record, which ends the file with its comment. Any other is damaged, since readers
/// don't agree on where the directory of such a file is. It is read apart from ZIPFoundation, which doesn't say what it
/// skips.
private struct ZIPDirectory {
    struct Damaged: Error {}

    /// How many entries the directory has.
    let entries: Int

    /// How far before the end of the file ZIPFoundation looks for the end record first. One before that is followed by more
    /// than its comment can be.
    private static let longestEnd: UInt64 = 66_000

    /// - Parameter read: The archive's bytes from an offset on: fewer than asked for at its end.
    init(size: UInt64, read: (_ offset: UInt64, _ count: Int) throws -> Data) throws {
        func record(_ signature: UInt32, at offset: UInt64, count: Int) throws -> Fields? {
            let fields = Fields(bytes: [UInt8](try read(offset, count)))
            return fields.bytes.count == count && fields.uint32(at: 0) == signature ? fields : nil
        }
        // The last end record, as every reader takes it.
        let start = size - min(size, Self.longestEnd)
        let tail = try read(start, Int(size - start))
        guard let last = tail.dropLast(18).lastRange(of: Data([0x50, 0x4B, 0x05, 0x06])) else { throw Damaged() }
        let end = start + UInt64(last.lowerBound - tail.startIndex)
        guard let fields = try record(0x0605_4B50, at: end, count: 22), end + 22 + UInt64(fields.uint16(at: 20)) == size else {
            throw Damaged()
        }
        var (count, length, offset) = (UInt64(fields.uint16(at: 10)), UInt64(fields.uint32(at: 12)), UInt64(fields.uint32(at: 16)))
        var directoryEnd = end
        // A ZIP64 archive has its own end record and a locator right before this one, whose numbers are the same or say to
        // look there.
        if end > 76, let locator = try record(0x0706_4B50, at: end - 20, count: 20) {
            directoryEnd = end - 76
            guard locator.uint64(at: 8) == directoryEnd, let large = try record(0x0606_4B50, at: directoryEnd, count: 56),
                  [large.uint64(at: 32), UInt64(UInt16.max)].contains(count),
                  [large.uint64(at: 40), UInt64(UInt32.max)].contains(length),
                  [large.uint64(at: 48), UInt64(UInt32.max)].contains(offset) else { throw Damaged() }
            (count, length, offset) = (large.uint64(at: 32), large.uint64(at: 40), large.uint64(at: 48))
        }
        // 46 bytes are the least a record has.
        guard offset <= directoryEnd, length == directoryEnd - offset, count <= length / 46 else { throw Damaged() }
        guard count <= CheckedArchive.maximumEntries else {
            entries = Int(clamping: count)
            return
        }
        var position = offset
        for _ in 0..<count {
            guard let fields = try record(0x0201_4B50, at: position, count: 46) else { throw Damaged() }
            position += 46 + [28, 30, 32].reduce(0) { $0 + UInt64(fields.uint16(at: $1)) }
        }
        guard position == directoryEnd else { throw Damaged() }
        entries = Int(count)
    }

    /// A record's little-endian numbers.
    private struct Fields {
        let bytes: [UInt8]

        private func value(at offset: Int, _ count: Int) -> UInt64 {
            bytes[offset..<offset + count].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        func uint16(at offset: Int) -> UInt16 { UInt16(value(at: offset, 2)) }
        func uint32(at offset: Int) -> UInt32 { UInt32(value(at: offset, 4)) }
        func uint64(at offset: Int) -> UInt64 { value(at: offset, 8) }
    }
}

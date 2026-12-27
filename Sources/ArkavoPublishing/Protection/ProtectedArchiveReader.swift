import Foundation
import ArkavoCatalog
import ArkavoMediaKit
import ZIPFoundation

/// Why a protected archive can't be read.
public enum RecordingProtectionError: Error, Equatable {
    case invalidTDFArchive
}

// MARK: - TDF Archive Reader

/// Reads the manifest and the entries of a protected recording's TDF ZIP archive. An archive is read only when its names
/// are unambiguous: a name twice, two names that differ in case alone, a name that leads out of the archive, two
/// manifests or more than 8,192 entries make it `invalidTDFArchive`, and so does an entry whose bytes aren't the ones
/// its size and checksum say.
public enum ProtectedArchiveReader {
    /// What kind of protected archive a `.tdf` is.
    public enum ArchiveFormat: Sendable, Equatable {
        /// A validated key envelope, or FairPlay profile v2 (fMP4/CBCS, one key per component).
        case fairPlay
        /// Anything else.
        case other
    }

    /// True when `FairPlayArchive` reads the manifest. A parsed dictionary cannot show a repeated key, so a caller that
    /// has the bytes uses `archiveFormat(at:)`.
    public static func isFairPlayArchive(manifest: [String: Any]) -> Bool {
        FairPlayArchive(manifest: manifest) != nil
    }

    /// Classifies the archive at `url` from its `manifest.json` bytes, as a player reads them. Throws for read
    /// failures, ambiguous manifest or policy JSON, or an envelope that fails validation. These failures are not
    /// "another format", so an app must not write over such an archive.
    public static func archiveFormat(at url: URL) throws -> ArchiveFormat {
        try archiveFormat(manifestData: try extractManifestData(from: url), at: url)
    }

    /// `archiveFormat(at:)` over `data`, the `manifest.json` already read from the archive at `url`, so a caller that
    /// needs the bytes too reads them once. A key envelope's payload is still read from `url`.
    public static func archiveFormat(manifestData data: Data, at url: URL) throws -> ArchiveFormat {
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw RecordingProtectionError.invalidTDFArchive
        }
        guard let parsed = try validatedFairPlayArchive(data) else { return .other }
        if parsed.isKeyEnvelope {
            _ = try validatedKeyEnvelope(for: parsed, manifestData: data, at: url)
        }
        return .fairPlay
    }

    /// Reads an envelope's payload from the entry its manifest names and validates the two together. Any failure is
    /// `invalidTDFArchive`.
    static func validatedKeyEnvelope(for archive: FairPlayArchive, manifestData: Data, at url: URL) throws -> Data {
        guard let name = archive.payloadEntryName else { throw RecordingProtectionError.invalidTDFArchive }
        let payload = try extractKeyEnvelope(named: name, from: url)
        do {
            try FairPlayKeyEnvelope.validateManifest(manifestData, payload: payload)
        } catch {
            throw RecordingProtectionError.invalidTDFArchive
        }
        return payload
    }

    /// A declared envelope is never read as another format. Every failure is `invalidTDFArchive`.
    static func validatedFairPlayArchive(_ data: Data) throws -> FairPlayArchive? {
        do {
            return try classifyFairPlayArchive(data)
        } catch let error as RecordingProtectionError {
            throw error
        } catch {
            throw RecordingProtectionError.invalidTDFArchive
        }
    }

    private static func classifyFairPlayArchive(_ data: Data) throws -> FairPlayArchive? {
        // Ambiguous bytes are refused before anything is read from them.
        try FairPlayPolicy.validateJSONStructure(data)
        if let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let info = root["encryptionInformation"] as? [String: Any] {
            if let value = info["policy"] {
                guard let encoded = value as? String, let bytes = Data(base64Encoded: encoded) else {
                    throw RecordingProtectionError.invalidTDFArchive
                }
                try FairPlayPolicy.validateJSONStructure(bytes)
            } else if isOpenTDFGCMShape(root) {
                throw RecordingProtectionError.invalidTDFArchive
            }
        }
        let result = FairPlayArchive(manifestData: data)
        if let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           root["schemaVersion"] as? String == "4.3.0",
           isOpenTDFGCMShape(root),
           result?.isKeyEnvelope != true {
            throw RecordingProtectionError.invalidTDFArchive
        }
        if result == nil,
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let info = root["encryptionInformation"] as? [String: Any],
           let encoded = info["policy"] as? String, let bytes = Data(base64Encoded: encoded),
           let policy = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
           policy["arkavo:fpsProfile"] != nil || policy["arkavo:components"] != nil {
            // A declared profile (envelope or v2) that fails validation is malformed, never another format.
            throw RecordingProtectionError.invalidTDFArchive
        }
        return result
    }

    /// The OpenTDF GCM payload shape a key envelope declares, whatever entry it names: a `reference` payload
    /// with a string `url` under AES-256-GCM.
    private static func isOpenTDFGCMShape(_ root: [String: Any]) -> Bool {
        guard let payload = root["payload"] as? [String: Any],
              payload["type"] as? String == "reference", payload["url"] is String,
              let info = root["encryptionInformation"] as? [String: Any] else { return false }
        return (info["method"] as? [String: Any])?["algorithm"] as? String == "AES-256-GCM"
    }

    /// Reads an opaque envelope payload from the entry `name`, with both declared and actual
    /// decompression bounds: more than AES-GCM's 12-byte nonce and 16-byte tag, at most
    /// `FairPlayKeyEnvelope.maximumPayloadSize`.
    static func extractKeyEnvelope(named name: String, from url: URL) throws -> Data {
        let archive = try CheckedArchive(url: url)
        guard let entry = archive.file(named: name) else { throw RecordingProtectionError.invalidTDFArchive }
        let data = try archive.contents(of: entry, maximum: FairPlayKeyEnvelope.maximumPayloadSize)
        guard data.count > 28 else { throw RecordingProtectionError.invalidTDFArchive }
        return data
    }

    /// Extract manifest.json from a TDF file
    /// - Parameter tdfURL: URL to the .tdf file
    /// - Returns: Parsed manifest as dictionary
    public static func extractManifest(from tdfURL: URL) throws -> [String: Any] {
        let manifestData = try extractManifestData(from: tdfURL)
        guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any] else {
            throw RecordingProtectionError.invalidTDFArchive
        }
        return manifest
    }

    /// Upper bound on decompressed `manifest.json` bytes from an untrusted `.tdf` archive.
    static let maximumManifestSize = CheckedArchive.maximumManifestSize

    /// The `manifest.json` bytes exactly as stored in a TDF file.
    public static func extractManifestData(from tdfURL: URL) throws -> Data {
        try CheckedArchive(url: tdfURL).manifest(legacy: false)
    }

    /// `extractManifestData(from:)` for an archive in memory, so a packaged archive can be read before it is written.
    static func extractManifestData(fromArchiveData data: Data) throws -> Data {
        try CheckedArchive(data: data).manifest(legacy: false)
    }

    /// How many bytes an extraction writes at most.
    struct ExtractionLimits {
        /// `manifest.json` and each playlist (`.m3u8`): text of a few hundred kilobytes for a recording of many hours.
        var text: UInt64
        /// Any other entry. None can be larger than the largest archive a recording may have, 4 GiB - 1.
        var entry: UInt64
        /// All entries together: the largest archive, and 16 MiB for text entries stored compressed.
        var total: UInt64

        static let recording = ExtractionLimits(text: UInt64(maximumManifestSize), entry: CatalogField.maxPayloadSize,
                                                total: CatalogField.maxPayloadSize + 16 * 1024 * 1024)

        func maximum(for path: String) -> UInt64 {
            path == "manifest.json" || path.lowercased().hasSuffix(".m3u8") ? text : entry
        }
    }

    /// Extract all files from a TDF archive to a directory
    /// - Parameters:
    ///   - tdfURL: URL to the .tdf file
    ///   - outputDirectory: Directory to extract files to
    /// - Returns: Array of extracted file URLs
    /// - Throws: `invalidTDFArchive` for an archive this type doesn't read, and for entries over the size limits. A
    ///   failure leaves none of the files this call wrote.
    public static func extractAllFiles(from tdfURL: URL, to outputDirectory: URL) throws -> [URL] {
        try extractAllFiles(from: tdfURL, to: outputDirectory, limits: .recording)
    }

    static func extractAllFiles(from tdfURL: URL, to outputDirectory: URL, limits: ExtractionLimits) throws -> [URL] {
        let archive = try CheckedArchive(url: tdfURL)
        // A destination is the output directory and the entry's own path, component by component: `CheckedArchive` refuses
        // the whole archive for a name that leads out of it, before a single byte is written.
        let planned = try archive.files.map { entry in
            guard let components = CheckedArchive.components(of: entry.path) else {
                throw RecordingProtectionError.invalidTDFArchive
            }
            return (entry, components.reduce(outputDirectory) { $0.appendingPathComponent($1) })
        }
        return try write(planned, of: archive, limits: limits)
    }

    /// Writes each planned entry to its destination, straight from the archive. The sizes the entries declare are
    /// checked before anything is written, and an entry with other bytes than it declares ends the call.
    private static func write(_ planned: [(entry: Entry, destination: URL)], of archive: CheckedArchive,
                              limits: ExtractionLimits) throws -> [URL] {
        var total: UInt64 = 0
        for (entry, _) in planned {
            let size = entry.uncompressedSize
            guard size <= limits.maximum(for: entry.path), size <= limits.total - total else {
                throw RecordingProtectionError.invalidTDFArchive
            }
            total += size
        }

        var written: [URL] = []
        do {
            for (entry, destination) in planned {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
                }
                written.append(destination)
                let handle = try FileHandle(forWritingTo: destination)
                defer { try? handle.close() }
                try archive.read(entry) { try handle.write(contentsOf: $0) }
                try handle.close()
            }
        } catch {
            for file in written { try? FileManager.default.removeItem(at: file) }
            throw error
        }
        return written
    }

    /// The names of the archive's file entries, in archive order.
    public static func entryNames(in tdfURL: URL) throws -> [String] {
        try CheckedArchive(url: tdfURL).files.map(\.path)
    }

    /// Writes only the named file entries, each straight into `outputDirectory`. A name that is empty, `.` or
    /// `..`, holds a path separator, or names no file entry fails the whole call with
    /// `invalidTDFArchive` before anything is written, and so do entries over the size limits. A failure leaves none
    /// of the files this call wrote.
    public static func extractEntries(named names: [String], from tdfURL: URL, to outputDirectory: URL) throws -> [URL] {
        try extractEntries(named: names, from: tdfURL, to: outputDirectory, limits: .recording)
    }

    static func extractEntries(named names: [String], from tdfURL: URL, to outputDirectory: URL,
                               limits: ExtractionLimits) throws -> [URL] {
        let archive = try CheckedArchive(url: tdfURL)
        var planned: [(entry: Entry, destination: URL)] = []
        for name in names {
            guard CheckedArchive.components(of: name) == [name],
                  let entry = archive.file(named: name)
            else { throw RecordingProtectionError.invalidTDFArchive }
            planned.append((entry, outputDirectory.appendingPathComponent(name)))
        }
        return try write(planned, of: archive, limits: limits)
    }
}

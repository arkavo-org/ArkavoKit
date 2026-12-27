import ArkavoCatalog
import Foundation

/// A listed recording whose `manifest.json` a catalog check asks for.
public struct CatalogManifestRequest: Hashable, Sendable {
    /// The entry's contentID, which names the recording to an app that finds it by name.
    public let contentID: String
    /// BLAKE3 of the recording's TDF bytes, 64 lowercase hex characters.
    public let payloadHash: String
    public let payloadSize: UInt64

    public init(contentID: String, payloadHash: String, payloadSize: UInt64) {
        self.contentID = contentID
        self.payloadHash = payloadHash
        self.payloadSize = payloadSize
    }
}

/// The `manifest.json` of the archive that has a given payload hash, with how that is known. A manifest names a policy and
/// a KAS, which an entry's title is sealed under and its check goes by, and nothing in it says which archive it is from.
/// So whoever makes one of these vouches that the bytes are stored in that very archive, by one of the ways of `Proof`.
/// There is no other: a source that can't say so has no manifest to give.
public struct RecordingManifest: Equatable, Sendable {
    public enum Proof: Equatable, Sendable {
        /// Read from a local copy of the archive, all of whose bytes were hashed on this device: their BLAKE3 is the
        /// payload hash. `RecordingManifest.read(archive:payloadHash:)` does both.
        case hashedArchive
        /// Read from another holder of the archive over iroh, in ranges asked for by the payload hash, each checked
        /// against that hash as it came, as `fetchRange(hash:offset:length:)` of IrohSwift's `IrohNode` and
        /// `IrohConnection` does, the archive's size included. The app finds the entry in such ranges alone.
        ///
        /// A plain HTTP answer is no such thing, over TLS and from the publishing node's own host either: it says what
        /// its server says. Neither is a hash of the manifest itself, which no catalog names.
        case verifiedRanges
        /// `CatalogManifestStore.store(_:for:)` kept it for this payload hash, where only the app writes.
        case kept
    }

    /// `manifest.json`, byte for byte.
    public let json: Data
    public let proof: Proof

    public init(json: Data, proof: Proof) {
        self.json = json
        self.proof = proof
    }

    /// The manifest of a local archive, or nil when its bytes aren't the payload. It reads the whole file: call it off the
    /// cooperative pool.
    public static func read(archive: URL, payloadHash: String) throws -> RecordingManifest? {
        try read(archive: archive, payloadHash: payloadHash, hash: { try IrohPublisher.archiveHash($0) },
                 manifest: { try CatalogTDF.manifestJSON(ofArchiveAt: $0) })
    }

    static func read(archive: URL, payloadHash: String, hash: (URL) throws -> String,
                     manifest: (URL) throws -> Data) throws -> RecordingManifest? {
        guard try hash(archive).utf8.elementsEqual(payloadHash.utf8) else { return nil }
        return RecordingManifest(json: try manifest(archive), proof: .hashedArchive)
    }
}

/// Where a catalog check gets the `manifest.json` of each listed recording. Every catalog update checks every entry
/// against its recording's manifest (`CatalogPublicationCheck`), so a later removal or publish needs the manifest of each
/// recording still listed. An entry no source has a manifest for refuses the update.
///
/// The app says where they come from: a file it kept, or the recording itself, here or read over iroh. This module looks
/// nowhere else, and checks no more than it is told: a source answers only with a manifest it can vouch for
/// (`RecordingManifest.Proof`), and with nil for any other.
public protocol CatalogManifestStore: Sendable {
    /// The manifest of the recording whose BLAKE3 is `payloadHash` and whose size is `size`, from anywhere the app can
    /// get and verify it, or nil when no source has it. A cancellation and a `URLError` thrown here end the update as
    /// they are; anything else thrown counts as no manifest.
    func manifest(for payloadHash: String, size: UInt64) async throws -> RecordingManifest?
    /// The same from what this device holds already: no request. It is asked for every entry of a live catalog read.
    func keptManifest(for payloadHash: String, size: UInt64) async -> RecordingManifest?
    /// Keeps `manifest` for `payloadHash`, replacing any earlier copy, where only the app writes.
    func store(_ manifest: RecordingManifest, for payloadHash: String) async throws

    /// `manifest(for:size:)` for several entries, by payload hash; an entry without one is left out. Implement it when
    /// one pass finds them all.
    func manifests(for entries: [CatalogManifestRequest]) async throws -> [String: RecordingManifest]
    /// The title the app shows for a listed recording this device has, for a refusal that names it; nil otherwise.
    /// - Parameter policyID: The recording's Policy ID, when its manifest gives one.
    func title(of entry: CatalogManifestRequest, policyID: String?) async -> String?
}

extension CatalogManifestStore {
    public func manifests(for entries: [CatalogManifestRequest]) async throws -> [String: RecordingManifest] {
        var found: [String: RecordingManifest] = [:]
        for entry in entries where found[entry.payloadHash] == nil {
            try Task.checkCancellation()
            do {
                found[entry.payloadHash] = try await manifest(for: entry.payloadHash, size: entry.payloadSize)
            } catch let error where isCancellation(error) || error is URLError {
                throw error
            } catch {
                continue
            }
        }
        return found
    }

    public func title(of _: CatalogManifestRequest, policyID _: String?) async -> String? { nil }
}

/// The manifests an app keeps in a folder: one file per payload hash. Keep the folder out of a cache, since a recording
/// deleted from the device after it was published still has to be checked. A manifest names a TDF's policy and KAS,
/// never a key.
public struct CatalogManifestDirectory: CatalogManifestStore {
    let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func manifest(for payloadHash: String, size: UInt64) -> RecordingManifest? {
        keptManifest(for: payloadHash, size: size)
    }

    public func keptManifest(for payloadHash: String, size _: UInt64) -> RecordingManifest? {
        manifest(payloadHash: payloadHash).map { RecordingManifest(json: $0, proof: .kept) }
    }

    /// The kept manifest of the recording whose BLAKE3 is `payloadHash`, or nil when there is none or the hash is not
    /// 64 lowercase hex.
    public func manifest(payloadHash: String) -> Data? {
        guard let url = fileURL(payloadHash: payloadHash) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Keeps `manifest` for `payloadHash`, replacing any earlier copy. A hash that is not 64 lowercase hex is refused.
    public func store(_ manifest: RecordingManifest, for payloadHash: String) throws {
        guard let url = fileURL(payloadHash: payloadHash) else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try manifest.json.write(to: url, options: .atomic)
    }

    /// Before a re-protect writes over `archive`, the recording whose catalog entry lists `payloadHash`: keeps the
    /// archive's manifest under that hash, so every later catalog check of the entry still finds it once the archive is
    /// another payload. Only when there is no manifest for `payloadHash`, and only when the archive is that payload:
    /// its BLAKE3 is `knownHash` when the app already hashed this version of the file, else `hash` computes it. Never
    /// throws: a failure keeps nothing. Returns whether a manifest was kept. Call it off the main actor.
    @discardableResult
    public func keepBeforeReprotect(archive: URL, payloadHash: String, knownHash: String?,
                                    hash: (URL) throws -> String = { try IrohPublisher.archiveHash($0) },
                                    manifest: (URL) throws -> Data = { try CatalogTDF.manifestJSON(ofArchiveAt: $0) }) -> Bool {
        guard self.manifest(payloadHash: payloadHash) == nil else { return false }
        do {
            guard let read = try RecordingManifest.read(archive: archive, payloadHash: payloadHash,
                                                        hash: { try knownHash ?? hash($0) }, manifest: manifest)
            else { return false }
            try store(read, for: payloadHash)
            return true
        } catch {
            return false
        }
    }

    /// `<directory>/<payloadHash>.json`; the hash check keeps every name inside the directory.
    private func fileURL(payloadHash: String) -> URL? {
        guard CatalogField.isLowercaseHexDigest(payloadHash) else { return nil }
        return directory.appendingPathComponent("\(payloadHash).json", isDirectory: false)
    }
}

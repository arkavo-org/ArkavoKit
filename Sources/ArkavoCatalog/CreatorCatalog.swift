import CryptoKit
import Foundation

/// Why bytes are not an `arkavo.creator-catalog/2` document, or a catalog can't be written as one. An entry's error
/// carries its position in `entries`.
///
/// `critical`, `unsupportedCritical`, `profile`, `unsupportedProfile` and `profileTooDeep` came with the profile, and
/// `keys` no longer covers a key that is unknown: a `switch` written before them needs a case for each, or a `default`.
public enum CreatorCatalogError: Error, Sendable, Equatable {
    /// `tooLarge`: more than `CreatorCatalog.maxDocumentBytes` to read, or `maxEncodedBytes` to write. `keys`: `schema`,
    /// `owner` or `entries` is missing.
    case tooLarge, malformed, keys, schema, owner, entries, tooManyEntries
    case entryKeys(Int), contentID(Int), duplicateContentID(Int), version(Int), payloadHash(Int), payloadSize(Int)
    /// `metadata` is not canonical base64url of 1–65,536 bytes.
    case metadata(Int)
    /// `critical` is not a list of different keys that the document has, besides `schema`, `owner`, `entries` and
    /// `critical`.
    case critical
    /// The document can't be read without understanding the key at this position in `critical`, which this version doesn't
    /// know.
    case unsupportedCritical(Int)
    /// The profile has a field a reader would drop. Only writing throws it; reading a document lists it in
    /// `CreatorCatalog.issues`.
    case profile(AccountProfileIssue)
    /// The catalog has a profile this version can't read, which `setProfile(_:)` doesn't replace.
    case unsupportedProfile
    /// `setProfile(_:)` was given a profile of more than `AccountProfile.maxDepth` levels, which the document has no room
    /// for. It is a guard: `AccountProfile` neither reads nor makes such a profile.
    case profileTooDeep
}

/// What a reader found wrong with an optional part of a `/2` document. It never costs the catalog.
public enum CreatorCatalogIssue: Sendable, Equatable {
    /// `profile` is not an object, so the catalog has no profile and `profile` is not written again.
    case profileNotAnObject
    case profile(AccountProfileIssue)
}

/// Why a fetched catalog is not the one a verified pointer names. `CatalogEnvelope.verify` checks the envelope's bytes
/// (the first three cases); `CreatorCatalog.decode(_:owner:)` checks its decrypted payload (`invalid`, `ownerMismatch`);
/// `CreatorCatalog.checkIndexHash(against:)` checks its entries against a `/2` pointer's `indexHash`
/// (`indexHashMismatch`).
public enum CatalogDocumentError: Error, Sendable, Equatable {
    case tooLarge, sizeMismatch, hashMismatch
    case invalid(CreatorCatalogError)
    case ownerMismatch
    /// The entries are not the index the `/2` pointer signs: their `canonicalIndexHash()` is not its `indexHash`.
    case indexHashMismatch
}

/// A creator's catalog, `arkavo.creator-catalog/2` (tdf-iroh-s3 `docs/creator-catalogs.md`, as amended on
/// tdf-iroh-s3#38 on 2026-10-27). The document is the payload of one ZTDF, the envelope (`CatalogEnvelope`), whose bytes
/// the signed pointer names. Each entry carries its metadata TDF inside the document: a small ZTDF under the
/// recording's policy whose payload is `CatalogEntryMetadata`. The node never decrypts the envelope, so a publish also
/// sends the entries, without their metadata, in the clear as `index` (`encodedIndex()`), which the node checks and never
/// serves. The node doesn't check the metadata; Creator does, with `CatalogPublicationCheck`.
///
/// - One strict UTF-8 JSON object (`StrictJSON`: no byte-order mark, nothing after it, no repeated key at any depth, at
///   most 32 levels) of at most 4,194,304 bytes, with `schema`, `owner` and `entries`.
/// - At most 1,000 entries, each with exactly `contentID` (unique), `version`, `payloadHash`, `payloadSize` and
///   `metadata`, the metadata ZTDF's bytes in canonical unpadded base64url (`Base64URL`), 1–65,536 bytes decoded.
///   Integers are JSON integers: no sign, fraction, exponent or leading zero.
/// - `critical`, optional: an array of the document's other keys that a reader must understand, each named once. A reader
///   that doesn't know one of them refuses the document (`.unsupportedCritical`). It is about the document's own keys: a
///   profile has its own `critical`, which never refuses the document.
/// - Any other key, optional: a reader that doesn't know it ignores it, and keeps its value when it writes the document
///   again (`unknownKeys`). So a later version can add a key that older readers skip, or one that stops them.
///
/// Any broken rule above refuses the whole document; nothing is repaired or skipped. The one optional key this version
/// knows is different:
/// - `profile`: the owner's `AccountProfile`. What is wrong with it never refuses the document, whether or not `critical`
///   names it: a `profile` that is not an object is no profile, a field that breaks its rules is left out, a profile that
///   can't be read because of its own `critical` is kept and not shown, and `issues` lists each.
///
/// **A document with any key but the three required ones is refused whole by readers from before `critical`**, which then
/// show no catalog. An app writes a profile only once no such reader is in use.
///
/// `encoded()` runs the same checks on what it writes, and refuses a profile a reader would drop a field of, so it never
/// produces a document the node or a reader refuses or reads differently.
public struct CreatorCatalog: Sendable, Equatable {
    public static let schema = "arkavo.creator-catalog/2"
    /// The largest document a reader takes: no envelope can hold more (`CatalogEnvelope.maxBytes`).
    public static let maxDocumentBytes = 4_194_304
    /// The largest document `encoded()` writes: 4,177,920 bytes, `maxDocumentBytes` less 16,384 for the ZTDF around it,
    /// whose manifest and archive headers take about 3,600 with one ML-KEM-1024 key access object. Versions before the
    /// profile wrote up to `maxDocumentBytes`, which no envelope could then hold.
    ///
    /// The entries, the profile and any unknown keys share it, so what is left is `maxEncodedBytes - encodedSize`. A
    /// profile takes `AccountProfile.encodedSize` and 11 bytes for its key: 525,399 with every field at its limit. How many
    /// entries fit depends on their metadata TDFs. Measured with one ML-KEM-1024 key access object, a title of 40
    /// characters and a contentID of 36; the size of a TDF varies by some tens of bytes from one sealing to the next:
    ///
    /// | Attributes of the recording | Metadata TDF, bytes | Entry, bytes | Entries, no profile | Entries, full profile |
    /// | --: | --: | --: | --: | --: |
    /// | 1 | 3,828 | 5,288 | 790 | 690 |
    /// | 3 | 4,141 | 5,706 | 732 | 640 |
    /// | 32 | 8,726 | 11,819 | 353 | 309 |
    public static let maxEncodedBytes = maxDocumentBytes - 16_384
    public static let maxEntries = 1_000
    /// The viewer's limit on a metadata TDF.
    public static let maxMetadataSize = 65_536

    private static let requiredKeys: Set<StrictJSON.Key> = ["schema", "owner", "entries"]
    /// The optional keys this version understands, which `critical` may name.
    private static let extensionKeys: Set<StrictJSON.Key> = ["profile"]
    private static let entryKeys: Set<StrictJSON.Key> = ["contentID", "version", "payloadHash", "payloadSize", "metadata"]
    private static let indexKeys: Set<StrictJSON.Key> = ["contentID", "version", "payloadHash", "payloadSize"]

    /// One listed recording.
    public struct Entry: Sendable, Equatable {
        /// The item's ID. New publishes use the recording's Policy ID, its lowercase TDF policy `uuid`: a UUID-shaped
        /// `contentID` must be exactly that, at version 1 (`CatalogPublicationCheck`). Older `rec-…` IDs stay as they are.
        public var contentID: String
        /// 1 to 2^53 − 1. A republish with a different payload uses a larger version, except under a Policy ID, whose
        /// version is always 1: a new file is a new Policy ID.
        public var version: UInt64
        /// BLAKE3 of the recording's TDF bytes, 64 lowercase hex characters.
        public var payloadHash: String
        public var payloadSize: UInt64
        /// The metadata ZTDF's bytes, 1–65,536 of them. Its payload is a `CatalogEntryMetadata`.
        public var metadata: Data

        public init(contentID: String, version: UInt64, payloadHash: String, payloadSize: UInt64, metadata: Data) {
            self.contentID = contentID
            self.version = version
            self.payloadHash = payloadHash
            self.payloadSize = payloadSize
            self.metadata = metadata
        }

        fileprivate var json: CanonicalJSON {
            CanonicalJSON(.object([
                "contentID": .string(contentID),
                "version": .number(String(version)),
                "payloadHash": .string(payloadHash),
                "payloadSize": .number(String(payloadSize)),
                "metadata": .string(Base64URL.encode(metadata)),
            ]))
        }
    }

    public let owner: String
    /// Ordered by `contentID`. Order carries no meaning in the format.
    public private(set) var entries: [Entry]
    /// What the owner says about their account. `setProfile(_:)` changes it.
    public private(set) var profile: AccountProfileField = .absent {
        didSet { if profile == .absent { critical.remove("profile") } }
    }
    /// What reading the document left out or could not show. It describes the bytes that were read: changing the catalog
    /// doesn't change it, it is empty for a catalog that was not decoded, and it is not part of equality.
    public private(set) var issues: [CreatorCatalogIssue] = []
    private var unknown: UnknownMembers = [:]
    private var critical = CriticalKeys()

    /// The document's keys this version doesn't know, kept when it is written.
    public var unknownKeys: [String] { unknown.names }

    public init(owner: String, entries: [Entry] = []) {
        self.owner = owner
        self.entries = entries.sorted { Self.precedes($0.contentID, $1.contentID) }
    }

    /// The same document. `issues` don't count, since a document written without what they name is the same catalog.
    public static func == (lhs: CreatorCatalog, rhs: CreatorCatalog) -> Bool {
        lhs.owner == rhs.owner && lhs.entries == rhs.entries && lhs.profile == rhs.profile
            && lhs.unknown == rhs.unknown && lhs.critical == rhs.critical
    }

    // MARK: - Changes

    public func entry(contentID: String) -> Entry? {
        entries.first { $0.contentID.utf8.elementsEqual(contentID.utf8) }
    }

    /// The version a publish of `payloadHash` as `contentID` takes, which its metadata must carry: 1 for a new
    /// contentID, the listed version when the payload is the same, and one more when it differs. Nil past `maxVersion`.
    /// For a listed Policy ID with a different payload that is 2, which `CatalogPublicationCheck` refuses
    /// (`policyIDVersion`): a new file under a Policy ID is a re-protect, which makes a new Policy ID.
    public func version(forPublishing contentID: String, payloadHash: String) -> UInt64? {
        guard let listed = entry(contentID: contentID) else { return 1 }
        if listed.payloadHash.utf8.elementsEqual(payloadHash.utf8) { return listed.version }
        return listed.version < CatalogField.maxVersion ? listed.version + 1 : nil
    }

    /// Lists `entry`, replacing any entry with its contentID.
    public mutating func upsert(_ entry: Entry) {
        remove(contentID: entry.contentID)
        let index = entries.firstIndex { Self.precedes(entry.contentID, $0.contentID) } ?? entries.endIndex
        entries.insert(entry, at: index)
    }

    /// Drops a contentID. Returns whether it was listed.
    @discardableResult
    public mutating func remove(contentID: String) -> Bool {
        let countBefore = entries.count
        entries.removeAll { $0.contentID.utf8.elementsEqual(contentID.utf8) }
        return entries.count != countBefore
    }

    /// Sets the profile, or removes it when `profile` is nil. To change one, take `profile.value`, change its fields and set
    /// it again, which keeps what this version doesn't know of it; a new `AccountProfile` replaces everything.
    ///
    /// **Readers from before `critical` refuse a whole document that carries a profile**, and show none of its entries. An
    /// app sets one, even an empty one, only once no such reader is in use. Nothing in this package sets one by itself.
    ///
    /// It throws, and changes nothing:
    /// - `.unsupportedProfile` while the catalog has a profile this version can't read: a later version wrote it, and
    ///   replacing or removing it loses what it says. Whoever means to calls `discardUnsupportedProfile()` first.
    /// - `.profileTooDeep` for a profile the document has no room for.
    ///
    /// A field that breaks its rules is found when the catalog is encoded.
    public mutating func setProfile(_ profile: AccountProfile?) throws(CreatorCatalogError) {
        if case .unsupported = self.profile { throw .unsupportedProfile }
        if let profile, StrictJSON.parse(Data(profile.json.bytes), maxDepth: AccountProfile.maxDepth) == nil {
            throw .profileTooDeep
        }
        self.profile = profile.map(AccountProfileField.profile) ?? .absent
    }

    /// Removes a profile this version can't read, for good. Ask the owner first. Any other profile stays.
    public mutating func discardUnsupportedProfile() {
        if case .unsupported = profile { profile = .absent }
    }

    // MARK: - Encoding

    /// The document bytes: sorted keys and unescaped slashes. It throws, rather than produce a document the format
    /// refuses, the error `decode` would give those bytes; `.profile` for a profile field a reader would drop; and
    /// `.tooLarge` over `maxEncodedBytes`.
    public func encoded() throws(CreatorCatalogError) -> Data {
        let data = try checkedDocument()
        guard data.count <= Self.maxEncodedBytes else { throw .tooLarge }
        return data
    }

    /// The bytes of the document `encoded()` writes, whether or not it is valid or fits `maxEncodedBytes`.
    public var encodedSize: Int { json.bytes.count }

    /// The document bytes, once a reader reads this catalog back from them. A document that was read always passes, also
    /// one larger than `maxEncodedBytes`.
    private func checkedDocument() throws(CreatorCatalogError) -> Data {
        guard entries.count <= Self.maxEntries else { throw .tooManyEntries }
        let data = Data(json.bytes)
        let read = try Self.decode(data)
        for case .profile(let issue) in read.issues where !issue.isKept { throw .profile(issue) }
        guard read == self else { throw .malformed }
        return data
    }

    private var json: CanonicalJSON {
        var members = unknown
        members["schema"] = CanonicalJSON(.string(Self.schema))
        members["owner"] = CanonicalJSON(.string(owner))
        members["entries"] = CanonicalJSON(array: entries.map(\.json))
        members["profile"] = profile.json
        members[CriticalKeys.key] = critical.json
        return CanonicalJSON(object: members)
    }

    // MARK: - Decoding

    /// Decodes a document, accepting only one that follows the format. What is wrong with its `profile` is in `issues`.
    public static func decode(_ data: Data) throws(CreatorCatalogError) -> CreatorCatalog {
        guard data.count <= maxDocumentBytes else { throw .tooLarge }
        guard let root = StrictJSON.parse(data)?.object else { throw .malformed }
        guard requiredKeys.isSubset(of: root.keys) else { throw .keys }
        guard root["schema"] == .string(schema) else { throw .schema }
        let critical: CriticalKeys
        do throws(CriticalKeys.Fault) {
            critical = try CriticalKeys(root, understood: extensionKeys, required: requiredKeys)
        } catch {
            switch error {
            case .malformed: throw .critical
            case .unknown(let index): throw .unsupportedCritical(index)
            }
        }
        guard let owner = root["owner"]?.string, CatalogField.isValidSubject(owner) else { throw .owner }
        guard let items = root["entries"]?.array else { throw .entries }
        var catalog = CreatorCatalog(owner: owner, entries: try entries(items))
        catalog.unknown = UnknownMembers(root, except: requiredKeys.union(extensionKeys).union([CriticalKeys.key]))
        catalog.critical = critical
        // Last, since no profile takes its key out of `critical`.
        if let object = root["profile"]?.object {
            let (profile, issues) = AccountProfile.decode(object)
            catalog.profile = profile
            catalog.issues = issues.map(CreatorCatalogIssue.profile)
        } else {
            catalog.profile = .absent
            catalog.issues = root["profile"] == nil ? [] : [.profileNotAnObject]
        }
        return catalog
    }

    /// The document's entries: at most 1,000, each valid, with unique contentIDs.
    private static func entries(_ items: [StrictJSON]) throws(CreatorCatalogError) -> [Entry] {
        guard items.count <= maxEntries else { throw .tooManyEntries }
        var contentIDs = Set<[UInt8]>()
        var entries: [Entry] = []
        entries.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            let entry = try self.entry(item, index: index)
            guard contentIDs.insert(Array(entry.contentID.utf8)).inserted else { throw .duplicateContentID(index) }
            entries.append(entry)
        }
        return entries
    }

    /// Decodes the decrypted payload of an envelope that `CatalogEnvelope.verify` checked against its pointer, and
    /// requires the pointer's owner: the format (`.invalid`), then the owner (`.ownerMismatch`).
    public static func decode(_ payload: Data, owner: String) throws(CatalogDocumentError) -> CreatorCatalog {
        let catalog: CreatorCatalog
        do {
            catalog = try decode(payload)
        } catch {
            throw .invalid(error)
        }
        guard catalog.owner.utf8.elementsEqual(owner.utf8) else { throw .ownerMismatch }
        return catalog
    }

    /// Checks this catalog, decrypted from the envelope `pointer` names, against the index the pointer signs: a `/2`
    /// pointer's `indexHash` must be this catalog's `canonicalIndexHash()` (`.indexHashMismatch`), and a catalog the format
    /// refuses is `.invalid`. A `/1` pointer signs no index, so there is nothing to check.
    ///
    /// The contract doesn't ask readers for this check, and `CatalogEnvelope.verify` and `decode(_:owner:)` don't run it:
    /// the node checks the clear index a publish sends against `indexHash`, and the document's entries agree with that index
    /// only by the creator's honesty. A reader that wants to refuse a document whose entries aren't the index its creator
    /// signed calls this after `decode(_:owner:)`.
    public func checkIndexHash(against pointer: CatalogPointer) throws(CatalogDocumentError) {
        guard let signed = pointer.indexHash else { return }
        let hash: String
        do {
            hash = try canonicalIndexHash()
        } catch {
            throw .invalid(error)
        }
        guard hash.utf8.elementsEqual(signed.utf8) else { throw .indexHashMismatch }
    }

    // MARK: - The index

    /// The entries in the clear, as a publish sends them in `index`: a JSON array, in the document's order, of each
    /// entry's `contentID`, `version`, `payloadHash` and `payloadSize`, without its metadata. It throws the error the
    /// document's encoding would.
    public func encodedIndex() throws(CreatorCatalogError) -> Data {
        _ = try encoded()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(entries.map(IndexEntry.init)) else { throw .malformed }
        return data
    }

    /// The `indexHash` a `/2` pointer signs (`CatalogPointer`): the lowercase hex SHA-256 of this catalog's canonical
    /// index, as the node computes it from the `index` a publish sends (tdf-iroh-s3 `docs/creator-catalogs.md`,
    /// `indexHash`). So the passkey covers the entries the node checks, whatever key and entry order `encodedIndex()`
    /// writes them in. The metadata is not covered. It is SHA-256, while `catalogHash` and `payloadHash` are BLAKE3.
    ///
    /// It covers `entries` alone: a profile and unknown keys don't change it. It throws the error the document's encoding
    /// would, so it never hashes entries the node refuses, except that a reader may ask it of any document it could read,
    /// also one larger than `maxEncodedBytes`.
    public func canonicalIndexHash() throws(CreatorCatalogError) -> String {
        _ = try checkedDocument()
        return Self.indexHash(entries.map(IndexEntry.init))
    }

    /// The canonical index of valid `entries`: sorted by the UTF-8 bytes of `contentID`, each written as
    /// `{"contentID":"<id>","version":<n>,"payloadHash":"<hex>","payloadSize":<n>}` with keys in exactly that order,
    /// joined with `,` inside `[` `]`, no whitespace. The empty index is `[]`. Nothing needs escaping: a valid contentID is
    /// `[A-Za-z0-9:._@-]` and a payloadHash is lowercase hex.
    static func canonicalIndex(_ entries: [IndexEntry]) -> Data {
        let items = entries.sorted { precedes($0.contentID, $1.contentID) }.map { entry in
            #"{"contentID":"\#(entry.contentID)","version":\#(entry.version),"payloadHash":"\#(entry.payloadHash)","payloadSize":\#(entry.payloadSize)}"#
        }
        return Data("[\(items.joined(separator: ","))]".utf8)
    }

    /// The lowercase hex SHA-256 of `canonicalIndex(entries)`.
    static func indexHash(_ entries: [IndexEntry]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var hex: [UInt8] = []
        for byte in SHA256.hash(data: canonicalIndex(entries)) {
            hex += [digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]]
        }
        return String(decoding: hex, as: UTF8.self)
    }

    /// One entry of an `index`.
    struct IndexEntry: Encodable, Equatable {
        let contentID: String
        let version: UInt64
        let payloadHash: String
        let payloadSize: UInt64

        init(contentID: String, version: UInt64, payloadHash: String, payloadSize: UInt64) {
            self.contentID = contentID
            self.version = version
            self.payloadHash = payloadHash
            self.payloadSize = payloadSize
        }

        init(_ entry: Entry) {
            self.init(contentID: entry.contentID, version: entry.version, payloadHash: entry.payloadHash,
                      payloadSize: entry.payloadSize)
        }
    }

    /// An `index` as the node reads it: a strict JSON array of 0–1,000 objects of exactly `contentID`, `version`,
    /// `payloadHash` and `payloadSize`, under the document's rules for those fields, with unique contentIDs.
    static func decodeIndex(_ data: Data) throws(CreatorCatalogError) -> [IndexEntry] {
        guard data.count <= maxDocumentBytes else { throw .tooLarge }
        guard let items = StrictJSON.parse(data)?.array else { throw .malformed }
        guard items.count <= maxEntries else { throw .tooManyEntries }
        var contentIDs = Set<[UInt8]>()
        var entries: [IndexEntry] = []
        for (index, item) in items.enumerated() {
            guard let object = item.object, Set(object.keys) == indexKeys else { throw .entryKeys(index) }
            let entry = try fields(object, index: index)
            guard contentIDs.insert(Array(entry.contentID.utf8)).inserted else { throw .duplicateContentID(index) }
            entries.append(entry)
        }
        return entries
    }

    private static func entry(_ value: StrictJSON, index: Int) throws(CreatorCatalogError) -> Entry {
        guard let object = value.object, Set(object.keys) == entryKeys else { throw .entryKeys(index) }
        let fields = try fields(object, index: index)
        guard let text = object["metadata"]?.string, let metadata = Base64URL.decode(text),
              (1...maxMetadataSize).contains(metadata.count) else { throw .metadata(index) }
        return Entry(contentID: fields.contentID, version: fields.version, payloadHash: fields.payloadHash,
                     payloadSize: fields.payloadSize, metadata: metadata)
    }

    /// The four fields an entry and an index entry share.
    private static func fields(_ object: [StrictJSON.Key: StrictJSON], index: Int) throws(CreatorCatalogError) -> IndexEntry {
        guard let contentID = object["contentID"]?.string, CatalogField.isValidContentID(contentID) else {
            throw .contentID(index)
        }
        guard let version = CatalogField.integer(object["version"], in: 1...CatalogField.maxVersion) else {
            throw .version(index)
        }
        guard let payloadHash = object["payloadHash"]?.string, CatalogField.isLowercaseHexDigest(payloadHash) else {
            throw .payloadHash(index)
        }
        guard let payloadSize = CatalogField.integer(object["payloadSize"], in: 1...CatalogField.maxPayloadSize) else {
            throw .payloadSize(index)
        }
        return IndexEntry(contentID: contentID, version: version, payloadHash: payloadHash, payloadSize: payloadSize)
    }

    /// contentIDs are ASCII, so byte order is the order the node and every reader see.
    private static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }
}

import Foundation
import OpenTDFKit

/// The parts of a ZTDF `manifest.json` the publication checks read: `payload.mimeType`, the policy decoded from
/// `encryptionInformation.policy` (standard base64 of a JSON object), and the `url` of each
/// `encryptionInformation.keyAccess` object. Reading it needs no key: every manifest is readable by anyone holding the
/// TDF's hash. It prints and reflects as a fixed text, so no policy value reaches a log.
public struct CatalogTDFManifest: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public let mimeType: String?
    /// The Policy ID: the policy's `uuid`, lowercased, when it is UUID-shaped in either case (`CatalogField.isUUIDShaped`);
    /// nil for any other value, as the node reads it.
    public var policyID: String? {
        guard let id = policy["uuid"]?.string, CatalogField.isUUIDShaped(id) else { return nil }
        return id.lowercased()
    }
    public let kasURLs: Set<String>
    let kasURLBytes: Set<[UInt8]>
    let policy: [StrictJSON.Key: StrictJSON]

    public static func == (lhs: CatalogTDFManifest, rhs: CatalogTDFManifest) -> Bool {
        let sameMime: Bool = switch (lhs.mimeType, rhs.mimeType) {
        case (nil, nil): true
        case (let a?, let b?): a.utf8.elementsEqual(b.utf8)
        default: false
        }
        return sameMime && lhs.kasURLBytes == rhs.kasURLBytes && lhs.policy == rhs.policy
    }

    /// The manifest of a ZTDF archive, read with OpenTDFKit's `TDFArchiveReader` (`manifest.json`, or the legacy
    /// `0.manifest.json`), as `init?(manifestJSON:)` reads it. Nil when the archive or its manifest can't be read.
    public init?(ztdf: Data, maxManifestBytes: Int = CreatorCatalog.maxMetadataSize) {
        guard let reader = try? TDFArchiveReader(data: ztdf),
              let manifest = try? reader.manifestData(maxSize: maxManifestBytes) else { return nil }
        self.init(manifestJSON: manifest)
    }

    /// Nil unless `manifestJSON` is one strict JSON object with a base64 JSON-object policy and a `keyAccess` array whose
    /// objects all have a string `url`. A strict object repeats no member name; the policy also has no member that is
    /// another spelling of `uuid` (`isOtherSpellingOfUUID`).
    public init?(manifestJSON: Data) {
        guard let manifest = StrictJSON.parse(manifestJSON)?.object,
              let information = manifest["encryptionInformation"]?.object,
              let encoded = information["policy"]?.string, let decoded = Data(base64Encoded: encoded),
              let policy = StrictJSON.parse(decoded)?.object,
              !policy.keys.contains(where: { Self.isOtherSpellingOfUUID($0.bytes) }),
              let keyAccess = information["keyAccess"]?.array else { return nil }
        var kasURLs = Set<String>()
        var kasURLBytes = Set<[UInt8]>()
        for object in keyAccess {
            guard let url = object.object?["url"]?.string else { return nil }
            kasURLs.insert(url)
            kasURLBytes.insert(Array(url.utf8))
        }
        self.mimeType = manifest["payload"]?.object?["mimeType"]?.string
        self.policy = policy
        self.kasURLs = kasURLs
        self.kasURLBytes = kasURLBytes
    }

    /// Whether a policy member name spells `uuid` in another case: a reader matching names without regard to case
    /// could take it for the Policy ID.
    static func isOtherSpellingOfUUID(_ name: [UInt8]) -> Bool {
        name.count == 4 && name != Array("uuid".utf8)
            && name.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 | 0x20 : $0 } == Array("uuid".utf8)
    }

    public var description: String { "TDF manifest" }
    public var debugDescription: String { "TDF manifest" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    /// `body.<key>` as a list, as the node reads it: absent, `null` or a `body` that is not an object give an empty list;
    /// any other value that is not an array gives nil, which matches nothing.
    func list(_ key: StrictJSON.Key) -> [StrictJSON]? {
        guard let body = policy["body"]?.object else { return [] }
        switch body[key] {
        case nil, .null?: return []
        case .array(let items)?: return items
        default: return nil
        }
    }
}

/// Why a metadata TDF may not stand for its recording in a catalog. The node no longer sees metadata TDFs, which travel
/// inside the envelope, so these are Creator's checks, carried over from the node's 8b–8d.
public enum CatalogMetadataRefusal: Error, Sendable, Equatable {
    /// The policy has a top-level key besides `uuid` and `body`, or lacks one of them.
    case extraPolicyKeys
    /// The policy has no Policy ID: its `uuid` is not UUID-shaped (`CatalogTDFManifest.policyID`).
    case noPolicyID
    /// `payload.mimeType` is not `CatalogEntryMetadata.mimeType`.
    case notCatalogMetadata
    /// The attributes, dissemination list or KAS URLs differ from the recording's.
    case policyMismatch
    /// The Policy ID is the recording's, compared lowercased.
    case reusesRecordingPolicyID
}

/// Why an envelope may not carry a catalog. The node refuses the first three (its checks 2 and 3 for `/2` on
/// `PUT /v2/catalogs`); the last two are the design's and Creator's own.
public enum CatalogEnvelopeRefusal: Error, Sendable, Equatable {
    /// `payload.mimeType` is not `CatalogEnvelope.mimeType`.
    case notACatalog
    /// The policy has a top-level key besides `uuid` and `body`, or lacks one of them.
    case extraPolicyKeys
    /// `body.dataAttributes` is not exactly one attribute that `CatalogEnvelope.isEnvelopeAttribute` accepts for the
    /// catalog's owner.
    case attribute
    /// The policy has no Policy ID: its `uuid` is not UUID-shaped (`CatalogTDFManifest.policyID`).
    case noPolicyID
    /// `body.dissem` is not empty.
    case dissemination
}

/// Why a `/2` catalog would be refused at publish. Each entry case names the entry by its position in `entries`.
public enum CatalogPublicationError: Error, Sendable, Equatable {
    /// The envelope's manifest is not a readable ZTDF manifest.
    case unreadableEnvelope
    case envelope(CatalogEnvelopeRefusal)
    /// No manifest was given for the entry's recording.
    case missingManifest(Int)
    /// The recording's manifest, or the manifest inside the entry's metadata TDF, is not a readable ZTDF manifest.
    case unreadableManifest(Int)
    /// The entry's recording has no Policy ID: its policy `uuid` is not UUID-shaped (`CatalogTDFManifest.policyID`). The
    /// license service, takedowns and the audit know an item only by its Policy ID, so such a recording is not listed.
    case recordingPolicyID(Int)
    /// The entry's `contentID` is UUID-shaped, so it names a Policy ID, and its `version` is not 1. A Policy ID names one
    /// protected file, which is never republished with another payload: a re-protect makes a new Policy ID. The node's
    /// 422 `entry <contentID>: a policy ID's version is 1`, checked before `contentIDNotPolicyID`.
    case policyIDVersion(Int)
    /// The entry's `contentID` is UUID-shaped but is not its recording's Policy ID, which it must equal as written: the
    /// lowercase policy uuid. An upper-case `contentID` never matches. The node's 422
    /// `entry <contentID> is not its recording's policy ID`.
    case contentIDNotPolicyID(Int)
    case metadata(Int, CatalogMetadataRefusal)
    /// The entry's metadata Policy ID is also the one of the entry at `first`, compared lowercased. The viewer unwraps all
    /// of a catalog's metadata in one bulk rewrap, and the KAS refuses repeated policy ids (the node's check 8e).
    case duplicatePolicyID(Int, first: Int)
    /// The entry's metadata Policy ID is the envelope's, compared lowercased.
    case reusesEnvelopePolicyID(Int)
    /// The entry's recording policy lacks the envelope's attribute, so someone who can open the entry couldn't open the
    /// catalog that lists it.
    case lacksCatalogAttribute(Int)
}

/// The checks on a `/2` catalog's TDFs before a publish. The node refuses an envelope or an index that breaks its rules
/// with a 422; it never sees the metadata TDFs, which travel inside the envelope, so this is the only check they get. The
/// document's and the index's own rules are `CreatorCatalog.encoded()`'s.
public enum CatalogPublicationCheck {
    /// Checks the envelope, then every entry in order: that its recording has a Policy ID, that a UUID-shaped `contentID`
    /// is that Policy ID at version 1 (`check(contentID:version:recordingPolicyID:index:)`), the metadata TDF inside
    /// the entry against its recording, the metadata's Policy ID against the envelope's and the entries' before it, then
    /// that its recording carries the envelope's attribute. `envelope` is the envelope's `manifest.json` bytes;
    /// `recordings` maps each `payloadHash` to that recording's.
    public static func check(_ catalog: CreatorCatalog, envelope: Data,
                             recordings: [String: Data]) throws(CatalogPublicationError) {
        guard let envelope = CatalogTDFManifest(manifestJSON: envelope) else { throw .unreadableEnvelope }
        let attribute: String
        do {
            attribute = try check(envelope: envelope, owner: catalog.owner)
        } catch {
            throw .envelope(error)
        }
        var policyIDs: [[UInt8]: Int] = [:]
        for (index, entry) in catalog.entries.enumerated() {
            guard let recordingJSON = recordings[entry.payloadHash] else { throw .missingManifest(index) }
            guard let recording = CatalogTDFManifest(manifestJSON: recordingJSON),
                  let metadata = CatalogTDFManifest(ztdf: entry.metadata) else { throw .unreadableManifest(index) }
            guard let recordingPolicyID = recording.policyID else { throw .recordingPolicyID(index) }
            try check(contentID: entry.contentID, version: entry.version, recordingPolicyID: recordingPolicyID,
                      index: index)
            do {
                try check(metadata: metadata, recording: recording)
            } catch {
                throw .metadata(index, error)
            }
            // check(metadata:recording:) passed, so the metadata has a Policy ID.
            guard let id = metadata.policyID else { throw .metadata(index, .noPolicyID) }
            let idBytes = Array(id.utf8)
            if let first = policyIDs[idBytes] { throw .duplicatePolicyID(index, first: first) }
            if id.utf8.elementsEqual((envelope.policyID ?? "").utf8) { throw .reusesEnvelopePolicyID(index) }
            policyIDs[idBytes] = index
            guard recording.list("dataAttributes")?.contains(where: {
                $0.object?["attribute"]?.string?.utf8.elementsEqual(attribute.utf8) == true
            }) == true else { throw .lacksCatalogAttribute(index) }
        }
    }

    /// Whether the entry at `index`, listing `contentID` at `version`, may stand for a recording whose Policy ID is
    /// `recordingPolicyID` (lowercase, as `CatalogTDFManifest.policyID` gives it), as the node checks it at publish. A
    /// UUID-shaped `contentID` (`CatalogField.isUUIDShaped`, either case) names a Policy ID: its `version` must be 1
    /// (checked first), and it must equal `recordingPolicyID` byte for byte. Any other `contentID`, such as `rec-…`, is
    /// not compared with the policy.
    static func check(contentID: String, version: UInt64, recordingPolicyID: String,
                      index: Int) throws(CatalogPublicationError) {
        guard CatalogField.isUUIDShaped(contentID) else { return }
        guard version == 1 else { throw .policyIDVersion(index) }
        guard contentID.utf8.elementsEqual(recordingPolicyID.utf8) else { throw .contentIDNotPolicyID(index) }
    }

    /// Whether `envelope` may carry the catalog of `owner`, in the node's order: the mime type, the policy's keys, then
    /// its one attribute; then the design's: the `uuid`, and an empty dissemination list. Returns the attribute, which
    /// every recording's `dataAttributes` must carry.
    @discardableResult
    static func check(envelope: CatalogTDFManifest, owner: String) throws(CatalogEnvelopeRefusal) -> String {
        guard let mimeType = envelope.mimeType, mimeType.utf8.elementsEqual(CatalogEnvelope.mimeType.utf8) else {
            throw .notACatalog
        }
        guard Set(envelope.policy.keys) == ["uuid", "body"] else { throw .extraPolicyKeys }
        guard let attributes = envelope.list("dataAttributes"), attributes.count == 1,
              let fqn = attributes[0].object?["attribute"]?.string,
              CatalogEnvelope.isEnvelopeAttribute(fqn, owner: owner) else { throw .attribute }
        guard envelope.policyID != nil else { throw .noPolicyID }
        guard envelope.list("dissem")?.isEmpty == true else { throw .dissemination }
        return fqn
    }

    /// Whether `metadata` may stand for `recording`, in the node's order: the policy's keys, its `uuid`, the mime type,
    /// then the attributes (`body.dataAttributes`), dissemination list (`body.dissem`) and KAS URLs, each compared as a
    /// set of whole JSON values. Last, the metadata's Policy ID must not be the recording's, compared lowercased.
    public static func check(metadata: CatalogTDFManifest,
                             recording: CatalogTDFManifest) throws(CatalogMetadataRefusal) {
        guard Set(metadata.policy.keys) == ["uuid", "body"] else { throw .extraPolicyKeys }
        guard let id = metadata.policyID else { throw .noPolicyID }
        guard let mimeType = metadata.mimeType, mimeType.utf8.elementsEqual(CatalogEntryMetadata.mimeType.utf8) else {
            throw .notCatalogMetadata
        }
        guard metadata.kasURLBytes == recording.kasURLBytes,
              sameSet(metadata.list("dataAttributes"), recording.list("dataAttributes")),
              sameSet(metadata.list("dissem"), recording.list("dissem")) else { throw .policyMismatch }
        if let recordingID = recording.policyID, recordingID.utf8.elementsEqual(id.utf8) {
            throw .reusesRecordingPolicyID
        }
    }

    /// Equal as sets: order and repeats ignored. Numbers compare as their text, so `1` and `1.0` differ.
    private static func sameSet(_ lhs: [StrictJSON]?, _ rhs: [StrictJSON]?) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs.allSatisfy(rhs.contains) && rhs.allSatisfy(lhs.contains)
    }
}

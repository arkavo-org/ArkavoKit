import ArkavoMediaKit
import CryptoKit
import Foundation

/// The catalog `contentID` of a recording: its Policy ID, the policy uuid of the protected TDF. The TDF is the
/// protected item, so a re-protected archive is another item with another contentID. An entry may instead carry a
/// file-name id (`fileKey(forRecordingFileName:)`), which is only matched, removed or replaced.
public enum CatalogContentID {
    private static let hyphenOffsets: Set<Int> = [8, 13, 18, 23]

    /// Whether `id` is UUID-shaped: 36 bytes, `-` at offsets 8, 13, 18 and 23, and a hex digit of either case
    /// everywhere else. Judged by those positions, never by length: `rec-` and 32 hex digits is also 36 bytes.
    public static func isUUIDShaped(_ id: String) -> Bool {
        hasUUIDShape(id, hexDigit: { isDigit($0) || isLetter($0, from: "a", to: "f") || isLetter($0, from: "A", to: "F") })
    }

    /// Whether `id` is a Policy ID as it is written: UUID-shaped, with every hex digit lowercase.
    public static func isPolicyID(_ id: String) -> Bool {
        hasUUIDShape(id, hexDigit: { isDigit($0) || isLetter($0, from: "a", to: "f") })
    }

    private static func hasUUIDShape(_ id: String, hexDigit: (UInt8) -> Bool) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 36 else { return false }
        return bytes.indices.allSatisfy { index in
            hyphenOffsets.contains(index) ? bytes[index] == UInt8(ascii: "-") : hexDigit(bytes[index])
        }
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isLetter(_ byte: UInt8, from first: Unicode.Scalar, to last: Unicode.Scalar) -> Bool {
        (UInt8(ascii: first)...UInt8(ascii: last)).contains(byte)
    }

    /// The Policy ID of a TDF policy object that is about to be written under: its `uuid`, read as ArkavoMediaKit reads
    /// the content-key id (`FairPlayPolicy.uuid(ofPolicyJSON:)`, which refuses ambiguous JSON), and only when it is a
    /// Policy ID already and the policy spells no other member `uuid` in another case (strict policy JSON parsing). The
    /// writer's side is strict: it never lowercases. Nil otherwise.
    public static func policyUUID(ofPolicyJSON policyJSON: Data) -> String? {
        guard let uuid = try? FairPlayPolicy.uuid(ofPolicyJSON: policyJSON), isPolicyID(uuid),
              let policy = (try? JSONSerialization.jsonObject(with: policyJSON)) as? [String: Any],
              hasOneSpellingOfUUID(policy) else { return nil }
        return uuid
    }

    /// Strict policy JSON parsing: at the top level of the policy, no member other than `uuid` equals `uuid` ignoring
    /// ASCII case (`UUID`, `Uuid`, …).
    static func hasOneSpellingOfUUID(_ policy: [String: Any]) -> Bool {
        !policy.keys.contains { key in
            let bytes = Array(key.utf8)
            return bytes != uuidName && bytes.count == uuidName.count
                && zip(bytes, uuidName).allSatisfy { byte, letter in byte == letter || byte == letter - 0x20 }
        }
    }

    /// `uuid` in ASCII; each letter's capital is 0x20 below it.
    private static let uuidName = Array("uuid".utf8)

    /// The Policy ID of a TDF, from its `manifest.json`. The manifest must be one unambiguous JSON object, as an
    /// archive is before it is classified, and its `encryptionInformation.policy` a base64 policy object, unambiguous
    /// too, whose `uuid` is UUID-shaped and which spells no other member `uuid` in another case (strict policy JSON
    /// parsing). A reader takes the hyphenated form with hex digits of either case and lowercases it at once, so the
    /// Policy ID it returns is always lowercase; it repairs nothing else. Nil otherwise.
    public static func policyUUID(ofManifestJSON manifestJSON: Data) -> String? {
        guard (try? FairPlayPolicy.validateJSONStructure(manifestJSON)) != nil,
              let root = (try? JSONSerialization.jsonObject(with: manifestJSON)) as? [String: Any],
              let information = root["encryptionInformation"] as? [String: Any],
              let encoded = information["policy"] as? String,
              let policyJSON = Data(base64Encoded: encoded),
              (try? FairPlayPolicy.validateJSONStructure(policyJSON)) != nil,
              let policy = (try? JSONSerialization.jsonObject(with: policyJSON)) as? [String: Any],
              hasOneSpellingOfUUID(policy),
              let uuid = policy["uuid"] as? String, isUUIDShaped(uuid) else { return nil }
        return uuid.lowercased()
    }

    /// Whether a UUID-shaped `contentID` names the Policy ID `policyID` (lowercase, as the reader gives it): equal once
    /// the contentID is lowercased too, since an entry another writer listed may carry either case.
    public static func names(_ contentID: String, policyID: String) -> Bool {
        contentID.lowercased().utf8.elementsEqual(policyID.utf8)
    }

    /// The contentID to link to a recording's file before a re-protect replaces its archive: the archive's Policy ID,
    /// only when the catalog lists it (`listedPayloadHash` is that entry's payload hash) and the archive is proven to
    /// be that payload (`archiveHash`, the BLAKE3 of its bytes, equals it). A link lets a later publish drop the entry,
    /// so a Policy ID alone is not enough. Nil otherwise.
    public static func linkBeforeReprotect(policyUUID: String?, listedPayloadHash: String?, archiveHash: String?) -> String? {
        guard let policyUUID, let listedPayloadHash, let archiveHash,
              archiveHash.utf8.elementsEqual(listedPayloadHash.utf8) else { return nil }
        return policyUUID
    }

    /// The FairPlay asset id of a recording protected under `policyJSON`: the policy's uuid, so the protected copy
    /// carries the Policy ID and nothing of the app's own. Throws `FairPlayProtectionError.invalidPolicyID` for a
    /// policy without one.
    public static func assetID(forPolicyJSON policyJSON: Data) throws -> String {
        guard let uuid = policyUUID(ofPolicyJSON: policyJSON) else { throw FairPlayProtectionError.invalidPolicyID }
        return uuid
    }

    /// A recording's file-name id: `rec-` and the first 32 hex characters of the SHA-256 of the recording
    /// file's name. Entries listed under one keep it until they are removed or replaced; it also names the
    /// recording's file in this device's links (`PublishedContentStore`).
    public static func fileKey(forRecordingFileName name: String) -> String {
        let digest = SHA256.hash(data: Data(name.utf8))
        return "rec-" + digest.map { String(format: "%02x", $0) }.joined().prefix(32)
    }

    /// The contentIDs `links` records for the recording file `fileName`.
    public static func recorded(forFileName fileName: String, in links: [String: String]) -> Set<String> {
        recorded(forFileKey: fileKey(forRecordingFileName: fileName), in: links)
    }

    static func recorded(forFileKey key: String, in links: [String: String]) -> Set<String> {
        Set(links.filter { $0.value == key }.keys)
    }

    /// How a recording stands in a catalog.
    /// - `publishID`: what a publish of the current archive lists, its Policy ID; nil without one.
    /// - `listedID`: the entry the recording is listed as: its Policy ID when listed; else a contentID this device
    ///   linked to the file (`recordedForFile`) that is listed, the first in byte order; else its file-name id when
    ///   listed; else nil.
    public static func catalogID(policyUUID: String?, fileName: String, isListed: (String) -> Bool,
                                 recordedForFile: Set<String>) -> (publishID: String?, listedID: String?) {
        if let policyUUID, isListed(policyUUID) { return (policyUUID, policyUUID) }
        if let linked = inByteOrder(recordedForFile).first(where: isListed) { return (policyUUID, linked) }
        let key = fileKey(forRecordingFileName: fileName)
        return (policyUUID, isListed(key) ? key : nil)
    }

    /// The contentIDs a publish of `contentID` may replace: the recording's file-name id, then every
    /// contentID this device linked to the file, in byte order, never `contentID` itself.
    public static func replacementCandidates(publishing contentID: String, fileName: String,
                                             recordedForFile: Set<String>) -> [String] {
        replacementCandidates(publishing: contentID, fileKey: fileKey(forRecordingFileName: fileName),
                              recordedForFile: recordedForFile)
    }

    static func replacementCandidates(publishing contentID: String, fileKey key: String,
                                      recordedForFile: Set<String>) -> [String] {
        ([key] + inByteOrder(recordedForFile.subtracting([key])))
            .filter { !$0.utf8.elementsEqual(contentID.utf8) }
    }

    /// The contentID a catalog `PUT` answer refuses for its Policy ID: of a 422 reading
    /// `entry <contentID> is not its recording's policy ID` or `entry <contentID>: a policy ID's version is 1`; nil for
    /// any other answer. The node checks every entry of the catalog it is sent, so the entry it names can be another
    /// than the one the update lists, and a removal can meet it too.
    static func nodeRefusedEntry(status: Int, message: String) -> String? {
        guard status == 422, message.hasPrefix(refusalPrefix) else { return nil }
        for suffix in refusalSuffixes where message.hasSuffix(suffix) {
            let contentID = String(message.dropFirst(refusalPrefix.count).dropLast(suffix.count))
            return contentID.isEmpty ? nil : contentID
        }
        return nil
    }

    private static let refusalPrefix = "entry "
    private static let refusalSuffixes = [" is not its recording's policy ID", ": a policy ID's version is 1"]

    /// The payload hash a catalog `PUT` answer says the node doesn't hold: of a 422 reading
    /// `payload <hash> is not ingested`; nil for any other answer. As with `nodeRefusedEntry`, the payload can be
    /// another entry's than the one the update lists.
    static func nodeUningestedPayload(status: Int, message: String) -> String? {
        guard status == 422, message.hasPrefix(uningestedPrefix), message.hasSuffix(uningestedSuffix) else { return nil }
        let hash = String(message.dropFirst(uningestedPrefix.count).dropLast(uningestedSuffix.count))
        return hash.isEmpty ? nil : hash
    }

    private static let uningestedPrefix = "payload "
    private static let uningestedSuffix = " is not ingested"

    /// The payload hash a catalog `PUT` answer says the node has no usable manifest for: of a 422 reading
    /// `payload <hash> manifest is not stored` or `payload <hash> manifest is unreadable`; nil for any other answer.
    /// Pushing the archive again writes the manifest again.
    static func nodeUnstoredManifest(status: Int, message: String) -> String? {
        guard status == 422, message.hasPrefix(uningestedPrefix) else { return nil }
        for suffix in unstoredManifestSuffixes where message.hasSuffix(suffix) {
            let hash = String(message.dropFirst(uningestedPrefix.count).dropLast(suffix.count))
            return hash.isEmpty ? nil : hash
        }
        return nil
    }

    private static let unstoredManifestSuffixes = [" manifest is not stored", " manifest is unreadable"]

    private static func inByteOrder(_ ids: Set<String>) -> [String] {
        ids.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}

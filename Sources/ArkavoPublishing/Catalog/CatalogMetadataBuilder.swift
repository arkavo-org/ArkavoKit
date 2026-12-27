import ArkavoCatalog
import Foundation

/// Why a recording's `manifest.json` can't give an entry's metadata its policy.
public enum CatalogRecordingPolicyError: Error, Equatable {
    /// Not a JSON object with `encryptionInformation.policy` (standard base64 of a JSON object) and a `keyAccess`
    /// array whose objects each have a string `url`.
    case unreadableManifest
    /// The policy has no `body` object.
    case noPolicyBody
    /// The key access objects name no KAS URL, or more than one distinct URL: a catalog TDF has one KAS.
    case notOneKAS
    /// The sealed metadata TDF is larger than `ArkavoCatalog.CreatorCatalog.maxMetadataSize`.
    case metadataTooLarge
}

/// What an entry's metadata takes from its recording's `manifest.json`: the policy `body` as its exact bytes,
/// the one KAS URL exactly as the manifest writes it, and the attribute FQNs to list for display. Never from a
/// constant or the tier names: `CatalogPublicationCheck` compares the metadata's attributes, dissemination list and
/// KAS URLs with the recording's as whole JSON values.
public struct RecordingPolicy: Equatable, Sendable {
    /// The policy's `body` object, byte for byte, when it holds only `dataAttributes` and `dissem`; otherwise an object
    /// of just those two members, each value byte for byte. Nothing else in the policy is copied.
    public let body: Data
    public let kasURL: String
    /// The `dataAttributes` attribute strings that `CatalogField.isAttributeFQN` accepts, the first 32.
    public let attributeFQNs: [String]
    /// Whether `attributeFQNs` holds a value other than one that says what the recording shows
    /// (`ContentMarkingScheme.attributePrefixes`). A policy with none (an empty list, members that are not attributes,
    /// or markings alone) names no audience, and nothing is sealed under it.
    public let hasAudienceAttribute: Bool

    public init(manifestJSON: Data, scheme: ContentMarkingScheme) throws(CatalogRecordingPolicyError) {
        guard let manifest = (try? JSONSerialization.jsonObject(with: manifestJSON)) as? [String: Any],
              let information = manifest["encryptionInformation"] as? [String: Any],
              let encoded = information["policy"] as? String, let policy = Data(base64Encoded: encoded),
              let keyAccess = information["keyAccess"] as? [Any] else { throw .unreadableManifest }
        var kasURLs: [String] = []
        for object in keyAccess {
            guard let url = (object as? [String: Any])?["url"] as? String else { throw .unreadableManifest }
            kasURLs.append(url)
        }
        guard Set(kasURLs).count == 1, let kasURL = kasURLs.first else { throw .notOneKAS }
        guard let policyMembers = RawJSON.members(of: policy), let rawBody = policyMembers["body"],
              let bodyMembers = RawJSON.members(of: rawBody) else { throw .noPolicyBody }

        let carried = ["dataAttributes", "dissem"]
        if Set(bodyMembers.keys).isSubset(of: carried) {
            body = rawBody
        } else {
            var rebuilt = Data("{".utf8)
            for key in carried {
                guard let value = bodyMembers[key] else { continue }
                if rebuilt.count > 1 { rebuilt.append(Data(",".utf8)) }
                rebuilt.append(Data("\"\(key)\":".utf8))
                rebuilt.append(value)
            }
            rebuilt.append(Data("}".utf8))
            body = rebuilt
        }
        self.kasURL = kasURL

        let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let dataAttributes = parsed?["dataAttributes"] as? [Any] ?? []
        let attributes = dataAttributes.compactMap {
            ($0 as? [String: Any])?["attribute"] as? String
        }
        attributeFQNs = Array(attributes.filter(CatalogField.isAttributeFQN).prefix(CatalogField.maxAttributeFQNs))
        hasAudienceAttribute = attributeFQNs.contains { !scheme.isMarking($0) }
    }
}

/// Builds and seals one entry's metadata TDF and returns the bytes the entry nests. It uploads nothing: the
/// metadata travels only inside the envelope's document.
enum CatalogMetadataBuilder {
    /// `CatalogEntryMetadata` of `publication` at `version`, sealed under the recording's policy body and KAS with
    /// `CatalogEntryMetadata.mimeType` and a fresh policy uuid. `version` must come from the catalog the same prepare
    /// read (`ArkavoCatalog.CreatorCatalog.version(forPublishing:payloadHash:)`), so each attempt seals its own.
    static func seal(_ publication: CatalogPublication, version: UInt64, policy: RecordingPolicy,
                     sealer: any CatalogTDFSealing) async throws -> Data {
        let payload = try CatalogEntryMetadata(
            contentID: publication.contentID, version: version, payloadHash: publication.payloadHash,
            title: publication.title, publishedAt: publication.publishedAt, attributeFQNs: policy.attributeFQNs).encoded()
        let sealed = try await sealer.seal(
            payload, policy: CatalogTDFPolicy(body: policy.body, kasURL: policy.kasURL),
            mimeType: CatalogEntryMetadata.mimeType)
        guard (1...ArkavoCatalog.CreatorCatalog.maxMetadataSize).contains(sealed.count) else {
            throw CatalogRecordingPolicyError.metadataTooLarge
        }
        return sealed
    }
}

/// Finds the exact bytes of a JSON object's top-level member values, so a value can be copied without re-serializing
/// it: a round trip through `JSONSerialization` can rewrite numbers and escapes, and the check compares whole values.
enum RawJSON {
    /// Each top-level member's value as its exact bytes, keyed by the decoded member name. Nil unless `data` is one
    /// JSON object, whitespace around it allowed, that names no member twice.
    static func members(of data: Data) -> [String: Data]? {
        var scanner = Scanner(bytes: [UInt8](data))
        guard let members = scanner.object(), scanner.atEnd else { return nil }
        // The scan only finds the spans; JSONSerialization checks that the whole is JSON.
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return nil }
        return members
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        private static let whitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]

        var atEnd: Bool {
            mutating get {
                skipWhitespace()
                return index == bytes.count
            }
        }

        mutating func skipWhitespace() {
            while index < bytes.count, Self.whitespace.contains(bytes[index]) { index += 1 }
        }

        mutating func object() -> [String: Data]? {
            skipWhitespace()
            guard consume(UInt8(ascii: "{")) else { return nil }
            var members: [String: Data] = [:]
            skipWhitespace()
            if consume(UInt8(ascii: "}")) { return members }
            while true {
                skipWhitespace()
                let keyStart = index
                guard string() else { return nil }
                guard let key = (try? JSONSerialization.jsonObject(
                    with: Data(bytes[keyStart..<index]), options: .fragmentsAllowed)) as? String else { return nil }
                skipWhitespace()
                guard consume(UInt8(ascii: ":")) else { return nil }
                skipWhitespace()
                let valueStart = index
                guard value(), members[key] == nil else { return nil }
                members[key] = Data(bytes[valueStart..<index])
                skipWhitespace()
                if consume(UInt8(ascii: ",")) { continue }
                return consume(UInt8(ascii: "}")) ? members : nil
            }
        }

        /// Steps over one value: a string, an object or array (its strings stepped over whole), or a literal or number.
        private mutating func value() -> Bool {
            guard index < bytes.count else { return false }
            switch bytes[index] {
            case UInt8(ascii: "\""):
                return string()
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                var depth = 0
                while index < bytes.count {
                    switch bytes[index] {
                    case UInt8(ascii: "\""):
                        guard string() else { return false }
                        continue
                    case UInt8(ascii: "{"), UInt8(ascii: "["):
                        depth += 1
                    case UInt8(ascii: "}"), UInt8(ascii: "]"):
                        depth -= 1
                        if depth == 0 {
                            index += 1
                            return true
                        }
                    default:
                        break
                    }
                    index += 1
                }
                return false
            default:
                let start = index
                while index < bytes.count, !Self.whitespace.contains(bytes[index]),
                      ![UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]")].contains(bytes[index]) {
                    index += 1
                }
                return index > start
            }
        }

        /// Steps over one string, its escapes included.
        private mutating func string() -> Bool {
            guard consume(UInt8(ascii: "\"")) else { return false }
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\\"):
                    index += 2
                case UInt8(ascii: "\""):
                    index += 1
                    return true
                default:
                    index += 1
                }
            }
            return false
        }

        private mutating func consume(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }
    }
}

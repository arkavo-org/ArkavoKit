import ArkavoMediaKit
import Foundation

/// What a TDF's policy names, read without any key, KAS or decryption.
enum PolicyAttributes {
    /// Every `dataAttributes` attribute string of `manifestJSON`'s policy, in the policy's order; nil when it is not
    /// one unambiguous JSON object with a readable policy body.
    static func read(manifestJSON: Data) -> [String]? {
        guard let body = policy(ofManifestJSON: manifestJSON)?["body"] as? [String: Any] else { return nil }
        return attributes(of: body)
    }

    /// Whether the policy of `manifestJSON` is one a recording is sealed with. ArkavoMediaKit's FairPlay packaging adds
    /// `arkavo:` members to it, such as `arkavo:components`. One of `uuid` and `body` alone is what a catalog's own TDFs have.
    /// Nil when it is not one unambiguous JSON object.
    static func isOfPackagedRecording(manifestJSON: Data) -> Bool? {
        policy(ofManifestJSON: manifestJSON).map { $0.keys.contains { $0.hasPrefix("arkavo:") } }
    }

    private static func policy(ofManifestJSON manifestJSON: Data) -> [String: Any]? {
        guard (try? FairPlayPolicy.validateJSONStructure(manifestJSON)) != nil,
              let root = (try? JSONSerialization.jsonObject(with: manifestJSON)) as? [String: Any],
              let information = root["encryptionInformation"] as? [String: Any],
              let encoded = information["policy"] as? String, let policyJSON = Data(base64Encoded: encoded),
              (try? FairPlayPolicy.validateJSONStructure(policyJSON)) != nil,
              let policy = (try? JSONSerialization.jsonObject(with: policyJSON)) as? [String: Any] else { return nil }
        return policy
    }

    /// The same of a policy's `body` alone.
    static func read(body: Data) -> [String]? {
        guard (try? FairPlayPolicy.validateJSONStructure(body)) != nil,
              let body = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        return attributes(of: body)
    }

    private static func attributes(of body: [String: Any]) -> [String] {
        let dataAttributes = body["dataAttributes"] as? [Any] ?? []
        return dataAttributes.compactMap { ($0 as? [String: Any])?["attribute"] as? String }
    }
}

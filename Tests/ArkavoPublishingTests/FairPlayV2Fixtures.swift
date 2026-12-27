import Foundation

/// Manifests of FairPlay archives with one key per component. Computed properties, so no non-Sendable global state.
enum FairPlayV2Fixtures {
    static let policyUUID = "3f1c9e2a-7b4d-4e8f-9a21-5c6d7e8f9a0b"
    /// base64(HMAC-SHA256(000102…0f, "arkavo:fps:component:v1:video"))
    static let videoKeyBinding = "9n5YWFmN3MC7g9kJH/tZ98P5JMMEGIz1C+zwHbchEB4="
    /// base64(HMAC-SHA256(101112…1f, "arkavo:fps:component:v1:audio"))
    static let audioKeyBinding = "rVO1aH+bdtNnKvDGX38OaorFTRMJsPMGbMJNGKKLU3Q="
    static let kasURL = "https://platform.arkavo.net/kas"
    static let wrappedKey = "d3JhcHBlZA=="

    static var video: [String: Any] { ["id": "video", "kind": "video", "keyBinding": videoKeyBinding] }
    static var audio: [String: Any] { ["id": "audio", "kind": "audio", "keyBinding": audioKeyBinding] }

    static var keyAccessObject: [String: Any] {
        ["type": "wrapped", "url": kasURL, "protocol": "kas", "wrappedKey": wrappedKey,
         "policyBinding": ["alg": "HS256", "hash": "YmluZGluZw=="]]
    }

    /// A manifest whose policy carries `components` as `arkavo:components` (nil leaves the key out),
    /// with `keyAccessCount` key access objects: by default one per component, or one.
    static func manifest(
        components: Any? = [FairPlayV2Fixtures.video, FairPlayV2Fixtures.audio],
        uuid: Any = FairPlayV2Fixtures.policyUUID,
        keyAccessCount: Int? = nil
    ) -> [String: Any] {
        var policy: [String: Any] = [
            "uuid": uuid,
            "arkavo:classification": ["filter": "passed", "flagged": [String](), "v": 1] as [String: Any],
            "body": [
                "dataAttributes": [["attribute": "https://patreon.arkavo.com/attr/campaign-tier/value/1234567_7654"]],
                "dissem": [String](),
            ] as [String: Any],
        ]
        if let components { policy["arkavo:components"] = components }
        let count = keyAccessCount ?? ((components as? [Any])?.count ?? 1)
        let policyJSON = try! JSONSerialization.data(withJSONObject: policy, options: [.sortedKeys])
        return ["encryptionInformation": [
            "type": "split",
            "policy": policyJSON.base64EncodedString(),
            "keyAccess": [[String: Any]](repeating: keyAccessObject, count: count),
            "method": ["algorithm": "AES-128-CBCS", "iv": "8PHy8/T19vf4+fr7/P3+/w==", "isStreamable": true] as [String: Any],
        ] as [String: Any]]
    }

    /// The video-and-audio manifest with `encryptionInformation.policy` replaced, verbatim.
    static func manifest(rawPolicy: Any) -> [String: Any] {
        replacing("policy", with: rawPolicy)
    }

    /// The video-and-audio manifest with `encryptionInformation.keyAccess` replaced, verbatim.
    static func manifest(keyAccess: Any) -> [String: Any] {
        replacing("keyAccess", with: keyAccess)
    }

    /// `manifest(components:)` as the bytes an archive's `manifest.json` holds.
    static func manifestData(components: Any? = [FairPlayV2Fixtures.video, FairPlayV2Fixtures.audio]) throws -> Data {
        try JSONSerialization.data(withJSONObject: manifest(components: components))
    }

    private static func replacing(_ key: String, with value: Any) -> [String: Any] {
        var result = Self.manifest()
        var info = result["encryptionInformation"] as! [String: Any]
        info[key] = value
        result["encryptionInformation"] = info
        return result
    }
}

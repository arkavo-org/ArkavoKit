import ArkavoMediaKit
import Foundation

// MARK: - FairPlay archive

/// A FairPlay archive's manifest: profile `fmp4-cbcs-fps` version 2, with one content key per media component, or a key
/// envelope.
///
/// ArkavoMediaKit owns the shape of version 2's component list. `FairPlayComponents.componentIDs(ofManifestJSON:)`
/// is the reading its `TDFContentKeyDelegate` answers keys from, so the keys the player requests are the
/// keys the delegate answers; it accepts only `video` or `video` then `audio`, each entry with exactly
/// `id`, `kind` and `keyBinding` in their version 2 forms, in JSON without repeated keys, and it throws
/// on a malformed list. A manifest that throws, like one without the list, is not version 2. What this type adds is
/// one key access per component, each with a non-empty `wrappedKey` and a `url`, and the policy uuid as
/// `FairPlayPolicy.policyID(ofPolicyBase64:)` reads it.
public struct FairPlayArchive: Equatable, Sendable {
    /// The policy `uuid`, lowercased: the content-key id each component's key URI starts with.
    public let policyUUID: String
    public let isKeyEnvelope: Bool
    /// An envelope's payload entry: the root-level archive entry its manifest's `payload.url` names
    /// (OpenTDF payload reference; OpenTDF fixes no name), under ArkavoMediaKit's
    /// `FairPlayKeyEnvelope.isPayloadEntryName(_:)`. Nil for profile v2.
    public let payloadEntryName: String?
    /// `[.video]`, or `[.video, .audio]` when the recording has sound.
    public let components: [FairPlayComponent]
    /// `keyAccess[0].url`, as written: check it with `TrustedKAS` before anything is sent there.
    public let kasURL: String
    /// `keyAccess[0].wrappedKey`. ArkavoMediaKit's `FairPlayManifestProtocol` still asks for one; with the
    /// manifest bytes present the delegate never sends it.
    public let wrappedKey: String

    /// `skd://<policy uuid>/<id>` for each component, in component order: what a player requests, and what
    /// `TDFContentKeyDelegate.keyIdentifiers` is for the same manifest bytes.
    public var keyIdentifiers: [String] {
        components.map { FairPlayPackage.keyURI(policyUUID: policyUUID, component: $0) }
    }

    /// Nil unless `manifestData` is a profile v2 FairPlay manifest: a base64 policy object whose Policy ID
    /// `FairPlayPolicy.policyID(ofPolicyBase64:)` gives (the reader's side: a `uuid` in either case, lowercased, under
    /// strict policy JSON parsing, as `TDFContentKeyDelegate` reads it) and whose `arkavo:components` ArkavoMediaKit
    /// reads, and one key access object per component, each with a non-empty `wrappedKey` and a `url`.
    public init?(manifestData: Data) {
        guard let ids = try? FairPlayComponents.componentIDs(ofManifestJSON: manifestData),
              case let components = ids.compactMap(FairPlayComponent.init(rawValue:)),
              components.count == ids.count,
              let manifest = (try? JSONSerialization.jsonObject(with: manifestData)) as? [String: Any],
              let info = manifest["encryptionInformation"] as? [String: Any],
              let policyBase64 = info["policy"] as? String,
              let policyData = Data(base64Encoded: policyBase64),
              let uuid = try? FairPlayPolicy.policyID(ofPolicyBase64: policyBase64),
              let keyAccess = info["keyAccess"] as? [[String: Any]],
              let policy = try? JSONSerialization.jsonObject(with: policyData) as? [String: Any],
              keyAccess.count == (policy["arkavo:fpsProfile"] == nil ? components.count : 1),
              keyAccess.allSatisfy({ ($0["wrappedKey"] as? String)?.isEmpty == false && $0["url"] is String }),
              let kasURL = keyAccess[0]["url"] as? String,
              let wrappedKey = keyAccess[0]["wrappedKey"] as? String
        else { return nil }
        if let marker = policy["arkavo:fpsProfile"] {
            guard marker as? String == FairPlayKeyEnvelope.profile,
                  manifest["schemaVersion"] as? String == "4.3.0",
                  let payload = manifest["payload"] as? [String: Any],
                  payload["type"] as? String == "reference",
                  let payloadEntryName = payload["url"] as? String, FairPlayKeyEnvelope.isPayloadEntryName(payloadEntryName),
                  payload["protocol"] as? String == "zip", payload["isEncrypted"] as? Bool == true,
                  (info["method"] as? [String: Any])?["algorithm"] as? String == "AES-256-GCM"
            else { return nil }
            self.isKeyEnvelope = true
            self.payloadEntryName = payloadEntryName
        } else {
            self.isKeyEnvelope = false
            self.payloadEntryName = nil
        }
        self.policyUUID = uuid
        self.components = components
        self.kasURL = kasURL
        self.wrappedKey = wrappedKey
    }

    /// The parsed `manifest.json` as a dictionary. Re-serializing keeps the policy's base64 string as it
    /// was, which is all the reading depends on, but it drops a repeated key that the bytes carry:
    /// anything that holds the bytes reads them with `init?(manifestData:)` instead.
    public init?(manifest: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(manifest),
              let data = try? JSONSerialization.data(withJSONObject: manifest)
        else { return nil }
        self.init(manifestData: data)
    }
}

// MARK: - What a player serves

extension FairPlayArchive {
    public enum LayoutError: Error, Equatable {
        case missingEntry(String)
        case unexpectedEntry(String)
    }

    /// The entries a player serves, in archive order: `master.m3u8` and, for each of
    /// this archive's components, `<id>.m3u8`, `<id>-init.mp4` and `<id>-segment<N>.m4s`. ArkavoMediaKit's
    /// `FairPlayPackage.isServed(_:)` decides the names, for either component; this archive serves only
    /// its own components'. Never `manifest.json` or an envelope's payload entry, which is read before this
    /// runs. Throws when the master playlist, a component's playlist or its init is missing, or when an
    /// entry is anything else.
    public func servedEntryNames(in entryNames: [String]) throws -> [String] {
        var seen = Set<String>()
        if let duplicate = entryNames.first(where: { !seen.insert($0).inserted }) {
            throw LayoutError.unexpectedEntry(duplicate)
        }
        let required = [FairPlayPackage.masterPlaylistName]
            + components.flatMap { [FairPlayPackage.playlistName($0), FairPlayPackage.initName($0)] }
        if let missing = required.first(where: { !entryNames.contains($0) }) {
            throw LayoutError.missingEntry(missing)
        }
        var served: [String] = []
        for name in entryNames where name != FairPlayPackage.manifestName && name != payloadEntryName {
            guard FairPlayPackage.isServed(name), name == FairPlayPackage.masterPlaylistName || isOwnComponentEntry(name)
            else { throw LayoutError.unexpectedEntry(name) }
            served.append(name)
        }
        return served
    }

    /// One of this archive's components' playlist, init or segments. `isServed` has checked the segment number.
    private func isOwnComponentEntry(_ name: String) -> Bool {
        components.contains { component in
            name == FairPlayPackage.playlistName(component) || name == FairPlayPackage.initName(component)
                || name.hasPrefix("\(component.rawValue)-segment")
        }
    }
}

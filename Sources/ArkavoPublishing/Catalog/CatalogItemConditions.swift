import ArkavoCatalog
import ArkavoMediaKit
import Foundation

/// How a TDF's DEK is wrapped, read from its `manifest.json` alone: no key, no KAS, no decryption.
public enum TDFKeyWrap: Equatable, Sendable {
    /// At least one key access object, and every one is `mlkem-wrapped` (ML-KEM-1024).
    case postQuantum
    /// At least one key access object, and some object is anything other than `mlkem-wrapped`: RSA-OAEP `wrapped`,
    /// `ec-wrapped`, or an object with no string `type`.
    case obsolete
    /// Not one unambiguous JSON object (`FairPlayPolicy.validateJSONStructure`: an object that repeats a key, a
    /// trailing comma, a non-finite number), or no `encryptionInformation.keyAccess` array with at least one object.
    /// Fails closed: it isn't `postQuantum`.
    case unreadable

    /// The key wrap of `manifestJSON`, from `encryptionInformation.keyAccess[].type`. The bytes are validated strictly
    /// first, as an archive is before it is classified (`ProtectedArchiveReader.archiveFormat`).
    public static func of(manifestJSON: Data) -> TDFKeyWrap {
        guard (try? FairPlayPolicy.validateJSONStructure(manifestJSON)) != nil,
              let root = (try? JSONSerialization.jsonObject(with: manifestJSON)) as? [String: Any],
              let information = root["encryptionInformation"] as? [String: Any],
              let keyAccess = information["keyAccess"] as? [Any], !keyAccess.isEmpty else { return .unreadable }
        let allMLKEM = keyAccess.allSatisfy { ($0 as? [String: Any])?["type"] as? String == "mlkem-wrapped" }
        return allMLKEM ? .postQuantum : .obsolete
    }
}

/// A condition that marks a catalog entry. While any entry is marked, `CatalogPublishGate` blocks every publish except
/// an update of a marked entry; a removal is never blocked, whichever entry it drops.
public enum CatalogItemCondition: Hashable, Sendable {
    /// The entry's metadata TDF, or the payload it lists, has a key that isn't wrapped with ML-KEM-1024.
    case obsoleteCrypto
}

/// Inspects a catalog entry for `CatalogItemCondition`s. It reads manifests it is given and sends nothing.
public enum CatalogItemInspector {
    /// `[.obsoleteCrypto]` when the metadata manifest is nil or not post-quantum, or when the payload manifest is given
    /// and is not post-quantum. Otherwise none. A nil payload manifest (none kept) leaves the metadata to
    /// decide.
    public static func conditions(metadataManifest: Data?, payloadManifest: Data?) -> Set<CatalogItemCondition> {
        guard let metadataManifest, TDFKeyWrap.of(manifestJSON: metadataManifest) == .postQuantum else {
            return [.obsoleteCrypto]
        }
        if let payloadManifest, TDFKeyWrap.of(manifestJSON: payloadManifest) != .postQuantum { return [.obsoleteCrypto] }
        return []
    }

    /// The conditions of `entry`, judged by the manifest inside its metadata TDF (read, never decrypted) and
    /// `payloadManifest`, the kept manifest of the payload it lists.
    public static func conditions(of entry: ArkavoCatalog.CreatorCatalog.Entry,
                                  payloadManifest: Data?) -> Set<CatalogItemCondition> {
        conditions(metadataManifest: try? CatalogTDF.manifestJSON(of: entry.metadata), payloadManifest: payloadManifest)
    }
}

/// Which catalog changes may go ahead while entries are marked. Removing always may, since it is a way out
/// of the blocked state; a publish may only when its archive is post-quantum and it updates a marked entry or nothing
/// is marked.
public enum CatalogPublishGate {
    public enum Change: Equatable, Sendable {
        /// Publishing or updating `contentID` with an archive whose key wrap is post-quantum or not. `replacing` are
        /// the contentIDs the publish drops for it, the entries of the recording's earlier archive: dropping a marked
        /// one updates it, as publishing under a marked contentID does.
        case publish(contentID: String, replacing: Set<String> = [], archiveIsPostQuantum: Bool)
        case hide
        case removeAll
    }

    public enum Verdict: Equatable, Sendable {
        case allowed
        /// The archive to publish isn't post-quantum: it must be protected again first.
        case obsoleteArchive
        /// `markedCount` entries are marked, and this change clears none of them.
        case blocked(markedCount: Int)
    }

    /// The verdict on `change` while the entries with content IDs `marked` are marked.
    public static func decide(_ change: Change, marked: Set<String>) -> Verdict {
        switch change {
        case .hide, .removeAll:
            return .allowed
        case let .publish(contentID, replacing, archiveIsPostQuantum):
            guard archiveIsPostQuantum else { return .obsoleteArchive }
            if marked.isEmpty || marked.contains(contentID) || !marked.isDisjoint(with: replacing) { return .allowed }
            return .blocked(markedCount: marked.count)
        }
    }
}

import Foundation

/// The app's own say before a recording is uploaded, and before it is listed. It runs right before the passkey prompt of
/// **every** signature that adds a publication to the catalog, and as the first step of each upload, with the archive's
/// `manifest.json` as stored and the session token of that moment. So it is asked again, before another prompt, whenever
/// saving the catalog needs another signature: another device saved meanwhile, the node refused the first one, or the
/// audience changed. That holds for a publish, for each of its retries, and for an upload that is listed later.
///
/// Throwing stops the publish: nothing is signed or sent from then on. Before the upload that is nothing at all, and the
/// app gets exactly the error thrown. At a later signature the archive is on the node, unlisted: the app gets a
/// `CatalogCommitFailure` with the error `.notApproved`, the one it threw (`CatalogCommitFailure.refusal`), and what
/// finishes the listing later, which asks again. An archive the catalog already lists needs neither a signature nor an
/// upload, and isn't asked about. Nor is another title for a listed recording (`IrohPublisher.rename`), which uploads nothing
/// and adds no publication. An app without a check of its own says so with a type that approves: there is no default.
public protocol UploadApproving: Sendable {
    func approve(manifestJSON: Data, authToken: String) async throws
}

/// Why a signature isn't asked for, on its way through the catalog's prepare: unwrapped before it reaches the app.
enum UploadRefusal: Error {
    /// What the app's `UploadApproving` threw.
    case app(any Error)
    /// What this device noted of the archive says that it isn't to be listed: there is nothing to finish later.
    case noted(IrohPublishError)

    var reason: any Error {
        switch self {
        case .app(let reason): reason
        case .noted(let reason): reason
        }
    }
}

/// Where a publish is.
public enum PublishPhase: Equatable, Sendable {
    /// Checking the archive, the account and the node. Nothing is sent but reads.
    case checking
    /// Reading, merging, sealing and checking the catalog.
    case readingCatalog
    /// The passkey sheet may be up.
    case signing
    /// `sent` of `total` bytes are on the node; nil while the transport can't tell.
    case uploading(sent: Int64?, total: Int64)
    /// The node has the bytes and is storing them.
    case confirming
    /// The catalog update is being saved.
    case saving
}

import Foundation

/// A publish that uploaded its archive but hasn't listed it: what an app keeps to finish it later, across a relaunch,
/// with `IrohPublisher.list(_:requiredStoredAudience:requiredNewAudience:phase:)`. It holds no key, token or signature.
public struct UnlistedPublication: Codable, Hashable, Sendable {
    /// The archive's Policy ID, which the catalog lists it under.
    public let policyID: String
    /// BLAKE3 of the archive's bytes, 64 lowercase hex characters.
    public let payloadHash: String
    public let payloadSize: UInt64
    /// The title the catalog entry gets.
    public let title: String
    public let publishedAt: Date
    /// The recording file's file-name id (`CatalogPublication.recordingKey`). What the listing replaces isn't kept: it is
    /// found when the listing is made, from what this device noted of the recording.
    public let recordingKey: String?
    /// The account that uploaded it: the only one that can list it.
    public let account: String

    public init(policyID: String, payloadHash: String, payloadSize: UInt64, title: String, publishedAt: Date,
                recordingKey: String?, account: String) {
        self.policyID = policyID
        self.payloadHash = payloadHash
        self.payloadSize = payloadSize
        self.title = title
        self.publishedAt = publishedAt
        self.recordingKey = recordingKey
        self.account = account
    }

    init(_ publication: CatalogPublication, account: String) {
        self.init(policyID: publication.contentID, payloadHash: publication.payloadHash,
                  payloadSize: publication.payloadSize, title: publication.title, publishedAt: publication.publishedAt,
                  recordingKey: publication.recordingKey, account: account)
    }

    /// - Parameter fileKey: The recording's file-name id as this device noted it at the upload; nil for an archive it has no
    ///   note of, which replaces nothing and is linked to no file.
    /// - Parameter recordedForFile: What this device listed or uploaded of that file (`PublishedContentStore`).
    func publication(manifest: Data, fileKey: String?, recordedForFile: Set<String>) -> CatalogPublication {
        CatalogPublication(contentID: policyID, payloadHash: payloadHash, payloadSize: payloadSize, title: title,
                           publishedAt: publishedAt, recordingManifest: manifest,
                           replacing: fileKey.map {
                               CatalogContentID.replacementCandidates(publishing: policyID, fileKey: $0,
                                                                      recordedForFile: recordedForFile)
                           } ?? [],
                           recordingKey: fileKey)
    }
}

/// A publish that failed after the upload: the catalog doesn't list the archive, or with `.outcomeUnknown` may list it. The
/// archive is on the node, but with `.ingestUnconfirmed` it may not be there yet: then the retry is
/// `IrohPublisher.list(_:requiredStoredAudience:requiredNewAudience:phase:)` with `unlisted`, which asks the node first, and
/// neither a commit of `prepared` nor another upload.
public struct CatalogCommitFailure: Error {
    public let publication: CatalogPublication
    /// The update to commit again; nil when there is none that can be sent (it is spent). With `.ingestUnconfirmed` don't
    /// commit it until the node holds the archive: sent before, it is refused with `.payloadNotIngested`.
    public let prepared: PreparedCatalogUpdate?
    public let error: IrohPublishError
    /// What the app's own `UploadApproving` threw, with the error `.notApproved`; nil with any other. The listing can be
    /// finished once the app approves: every way to do it asks again.
    public let refusal: (any Error)?
    /// The same publication as a value to keep across a relaunch.
    public let unlisted: UnlistedPublication

    init(publication: CatalogPublication, prepared: PreparedCatalogUpdate?, error: IrohPublishError, account: String,
         refusal: (any Error)? = nil) {
        self.publication = publication
        self.prepared = prepared
        self.error = error
        self.refusal = refusal
        unlisted = UnlistedPublication(publication, account: account)
    }
}

/// A publication the catalog lists once its update is saved.
public struct PublishedEntry: Sendable {
    public let publication: CatalogPublication
    /// The account whose catalog lists it.
    public let sub: String
    /// The contentID the catalog lists the archive under: the publication's own, or the one of the entry that already
    /// listed the same payload.
    public let contentID: String
    /// The contentIDs the update dropped for it: the entries of the recording's earlier archive.
    public let replaced: [String]
}

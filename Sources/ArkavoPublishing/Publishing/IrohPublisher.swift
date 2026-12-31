import ArkavoCatalog
import Foundation
import IrohSwift
import Synchronization

/// The stored session token, from a read that tells "none" from a read that failed.
public enum StoredSession: Equatable, Sendable {
    case value(String)
    case none
    case unreadable
}

/// Why a token can't carry an action after a sign-in.
public enum UnusableSignIn: Equatable, Sendable {
    case noToken
    case noSubject
    case expired
    /// The sign-in left the previous token, which expires within the margin.
    case notRenewed
}

/// Publishes FairPlay archives to the publishing node and keeps the creator's catalog: sign the catalog update, push
/// the archive over iroh, confirm the node ingested it, then save the update.
///
/// A cancelled task ends every step with `CancellationError`. The one exception is a catalog update that was already
/// sent: its outcome is `IrohPublishError.outcomeUnknown`, and the catalog has to be read.
public final class IrohPublisher: Sendable {
    public typealias PhaseHandler = @Sendable (PublishPhase) async -> Void

    public static let maximumArchiveSize = Int64(CatalogField.maxPayloadSize)

    /// How long a push waits for the node to confirm the archive unless the app says otherwise: 20 minutes. An archive can
    /// have gigabytes, and others can be ahead of it.
    public static let defaultIngestTimeout: TimeInterval = 1_200
    /// The waits between ingest polls, in seconds; the last repeats.
    static let ingestPollDelays: [TimeInterval] = [1, 2, 3, 5, 10, 15]
    /// How long a push waits, after its ingest is confirmed, for a node that records owners to record this one, asked
    /// every `ownerPollDelay`, the last time at the bound. When the wait ends without an owner the catalog is sent
    /// anyway, and the node decides.
    static let ownerTimeout: TimeInterval = 30
    /// The wait between two ownership reads after a push, in seconds.
    static let ownerPollDelay: TimeInterval = 2
    /// The `timeoutInterval` of an ownership read: how long it may go without data before it counts as no answer.
    static let ownershipReadTimeout: TimeInterval = 10
    /// How long before its expiry an app renews the sign-in, before a publish or a removal.
    public static let signInMargin: TimeInterval = 900
    /// Where an archive is hashed: a dispatch queue, off the cooperative pool.
    private static let hashQueue = DispatchQueue(label: "com.arkavo.ArkavoPublishing.archive-hash", qos: .userInitiated)
    /// An archive's iroh blob hash: lowercase hex BLAKE3 of the file's bytes, read memory-mapped. What a publish lists
    /// and the push returns. It reads the whole file: call it off the cooperative pool.
    public static let archiveHash: @Sendable (URL) throws -> String = { IrohBLAKE3.hex(try Data(contentsOf: $0, options: .alwaysMapped)) }

    private let serviceURL: URL
    private let expectedNodeID: String?
    private let transport: PublishingTransport
    private let tokenProvider: @Sendable () async -> String?
    /// The stored session token from a read that tells "none" from a read that failed, which `tokenProvider` cannot.
    private let sessionToken: @Sendable () async -> StoredSession
    /// The catalog service it lists and removes through.
    public let catalog: CatalogTagService
    private let node: @Sendable () async throws -> any PublishingNode
    private let blake3: @Sendable (Data) -> String
    private let published: PublishedContentStore
    private let publishEntitlement: String
    private let untitled: String
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let ingestTimeout: TimeInterval
    private let fileSize: @Sendable (URL) throws -> Int64
    /// The archive's iroh blob hash (lowercase hex BLAKE3 of its bytes), taken before the passkey prompt.
    private let fileHash: @Sendable (URL) throws -> String
    /// The archive's `manifest.json`, exactly as stored.
    private let recordingManifest: @Sendable (URL) throws -> Data
    /// The device token for the passkey token the publish session is about to send; nil sends none.
    private let deviceToken: @Sendable (_ authToken: String) async -> String?
    private let approval: any UploadApproving
    private let log: PublishingLog

    /// - Parameter serviceURL: The publishing node.
    /// - Parameter expectedNodeID: The endpoint ID that `GET /node` has to name, 64 lowercase hex characters. Any other
    ///   is refused before the prompt. Nil takes the node's word.
    /// - Parameter tokenProvider: The stored session token, read at each use.
    /// - Parameter sessionToken: The same read for `clearCatalog(of:)`, which tells "none" from a read that failed.
    /// - Parameter catalog: With the same `baseURL`, token and transport.
    /// - Parameter node: The app's own iroh node, asked for once a publish needs it. What it throws ends the publish,
    ///   and the app gets exactly that.
    /// - Parameter publishEntitlement: The attribute in the token's `arkavo_entitlements` claim of an account that may
    ///   publish.
    /// - Parameter untitled: The title sealed into an entry whose recording has none.
    /// - Parameter deviceToken: `DeviceTokenProvider.token(for:minimumFreshness:)`: asked before the publish session,
    ///   and again for what follows a push. The catalog service asks it before the catalog is saved.
    /// - Parameter approval: The app's own say before an upload and before each signature that lists one.
    /// - Parameter ingestTimeout: How long to wait after a push, in seconds, for the node to confirm the archive. The node
    ///   is asked at least once, and once more when the time is up; then it is `.ingestUnconfirmed`.
    /// - Parameter fileHash: Lowercase hex BLAKE3 of the file's bytes, which is what the push returns.
    /// - Parameter recordingManifest: The archive's `manifest.json` bytes; the metadata's policy comes from them.
    public init(serviceURL: URL,
                expectedNodeID: String?,
                transport: PublishingTransport,
                tokenProvider: @escaping @Sendable () async -> String?,
                sessionToken: @escaping @Sendable () async -> StoredSession,
                catalog: CatalogTagService,
                node: @escaping @Sendable () async throws -> any PublishingNode,
                published: PublishedContentStore,
                publishEntitlement: String,
                untitled: String,
                deviceToken: @escaping @Sendable (_ authToken: String) async -> String?,
                approval: any UploadApproving,
                blake3: @escaping @Sendable (Data) -> String = { IrohBLAKE3.hex($0) },
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                ingestTimeout: TimeInterval = IrohPublisher.defaultIngestTimeout,
                fileSize: @escaping @Sendable (URL) throws -> Int64 = {
                    (try FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value ?? 0
                },
                fileHash: @escaping @Sendable (URL) throws -> String = IrohPublisher.archiveHash,
                recordingManifest: @escaping @Sendable (URL) throws -> Data = { try CatalogTDF.manifestJSON(ofArchiveAt: $0) },
                log: PublishingLog = .silent) {
        self.serviceURL = serviceURL
        self.expectedNodeID = expectedNodeID
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.sessionToken = sessionToken
        self.catalog = catalog
        self.node = node
        self.blake3 = blake3
        self.published = published
        self.publishEntitlement = publishEntitlement
        self.untitled = untitled
        self.now = now
        self.sleep = sleep
        self.ingestTimeout = ingestTimeout
        self.fileSize = fileSize
        self.fileHash = fileHash
        self.recordingManifest = recordingManifest
        self.deviceToken = deviceToken
        self.approval = approval
        self.log = log
    }

    // MARK: - The sign-in

    /// Whether the sign-in needs renewing before a publish or a removal: the token has a `sub` but expires within
    /// `margin` (or has no `exp`). No token, or one without a `sub`, needs none: the action's `.notSignedIn` path
    /// applies.
    public static func signInNeedsRenewal(token: String?, now: Date, margin: TimeInterval = signInMargin) -> Bool {
        guard let token, CWTSubject.sub(fromToken: token) != nil else { return false }
        return !CWTSubject.isUnexpired(token, now: Int64((now + margin).timeIntervalSince1970))
    }

    /// Whether the token says, locally, that its account can't publish: true only when it carries the
    /// `arkavo_entitlements` claim and the claim, empty or not, lacks `publishEntitlement`. A token without the claim,
    /// or one that can't be read, is not refused here (false): the node decides.
    public static func lacksPublishEntitlement(token: String, publishEntitlement: String) -> Bool {
        guard let entitlements = CWTSubject.entitlements(fromToken: token) else { return false }
        return !entitlements.contains(publishEntitlement)
    }

    /// Why `token` can't carry an action after a sign-in, or nil when it can: it has a `sub`, is unexpired now, and
    /// either needs no renewal or is not `previous`, the token held before the sign-in. A fresh token that a fast clock
    /// or a short lifetime puts inside the margin still counts.
    public static func unusableSignIn(token: String?, previous: String?, now: Date) -> UnusableSignIn? {
        guard let token else { return .noToken }
        guard CWTSubject.sub(fromToken: token) != nil else { return .noSubject }
        guard CWTSubject.isUnexpired(token, now: Int64(now.timeIntervalSince1970)) else { return .expired }
        if signInNeedsRenewal(token: token, now: now), token == previous { return .notRenewed }
        return nil
    }

    // MARK: - Publishing

    /// Publishes an archive. Every check that can fail without a signature runs first: the token, the size, the
    /// entitlement, the audience, the archive's manifest (an archive that isn't post-quantum is `.obsoleteEncryption`,
    /// one that isn't a packaged recording `.recordingNotPackaged`, one without a Policy ID `.invalidPolicyID`), `GET /node` and the local node. Then the archive's hash and
    /// manifest name the publication: its contentID is the manifest's Policy ID, and it names the entries of the
    /// recording's earlier archive to replace. The catalog prepare reads, merges, seals, checks, asks `approval` and
    /// then asks for the passkey, while the creator is at the device. Only then the upload (`approval` again, the
    /// device token, the node's answer to whose the archive is, the session, the push, ingest, and on a node that records
    /// owners the wait for the record), which is skipped for an archive the catalog already lists and the node still holds,
    /// and last the catalog commit.
    ///
    /// Throws `IrohPublishError` for a failure before the commit, `CatalogCommitFailure` for one at it, for a session
    /// that is no longer the account's after the push, or for an archive the node hasn't confirmed in time
    /// (`.ingestUnconfirmed`), `CancellationError` for a cancelled task, and what `node` threw, or
    /// `approval` before the upload, unchanged. A commit that needs another signature which `approval` refuses is a
    /// `CatalogCommitFailure` too, with the error `.notApproved`. It is for the account signed in when it starts: once
    /// another one is, it is `.notSignedIn`.
    /// - Parameter title: The recording's title, and `fallbackTitle` the one used when it is empty.
    /// - Parameter requiredStoredAudience: Who the stored catalog may be for (`CatalogTagService.prepare`): for any other
    ///   the publish ends with `.storedAudienceMismatch` before the prompt, and so does a save that has to merge onto a
    ///   newer catalog. Nil allows any.
    /// - Parameter requiredNewAudience: Who the catalog may be sealed for with the recording in it: for any other it is
    ///   `.newAudienceMismatch`, at the same moments. Sealing it for others than now shows them everything it says, its
    ///   profile and every recording listed before included. Nil allows any.
    /// - Parameter onUploaded: Called once the node has the archive's bytes, before it confirms them. Keep the value
    ///   until the publish returns, and hand it to `list(_:requiredStoredAudience:requiredNewAudience:phase:)` when it
    ///   didn't, because the task was cancelled or the app ended. When the system ends the app during the push, this was
    ///   never called, even if every byte arrived: there is nothing to finish, and the next publish of the archive uploads
    ///   it again.
    /// - Returns: The entry the catalog lists the archive as, which is another entry's when the same payload was
    ///   already listed, with the contentIDs it replaced.
    public func publish(archive: URL, recordingFileName: String, title: String, fallbackTitle: String,
                        requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                        requiredNewAudience: Set<CatalogAudience.Kind>?,
                        phase: @escaping PhaseHandler = { _ in },
                        onUploaded: @escaping @Sendable (UnlistedPublication) async -> Void = { _ in })
        async throws -> PublishedEntry {
        await phase(.checking)
        guard let token = await tokenProvider(), let sub = CWTSubject.sub(fromToken: token) else {
            throw IrohPublishError.notSignedIn
        }
        settleNotes()
        let size = (try? fileSize(archive)) ?? 0
        guard size <= Self.maximumArchiveSize else { throw IrohPublishError.tooLarge(Self.maximumArchiveSize) }
        guard size > 0 else { throw IrohPublishError.notAccepted }
        try await checkListing(token: token, of: sub)
        // An archive that isn't post-quantum must be protected again first; the catalog prepare refuses it too. So must
        // an archive whose manifest gives no Policy ID, which names no item to list. A manifest that can't be read at
        // all is refused later, by the checks.
        let readManifest = self.recordingManifest
        let early = try? await onHashQueue {
            let manifest = try readManifest(archive)
            return (keyWrap: TDFKeyWrap.of(manifestJSON: manifest),
                    isPackaged: PolicyAttributes.isOfPackagedRecording(manifestJSON: manifest),
                    hasPolicyID: CatalogContentID.policyUUID(ofManifestJSON: manifest) != nil)
        }
        if early?.keyWrap == .obsolete {
            log("Publisher: the archive isn't post-quantum; nothing sent")
            throw IrohPublishError.obsoleteEncryption
        }
        if early?.isPackaged == false {
            log("Publisher: the archive isn't a packaged recording; nothing sent")
            throw IrohPublishError.recordingNotPackaged
        }
        if early?.hasPolicyID == false {
            log("Publisher: the archive's manifest gives no Policy ID; nothing sent")
            throw IrohPublishError.invalidPolicyID
        }

        let address = try await nodeAddress()
        if let limit = address.maxBlobBytes, size > limit { throw IrohPublishError.tooLarge(limit) }
        let local = try await node()

        let hash: String
        do {
            // Gigabytes, hashed synchronously: run it on a dispatch queue's thread, so it never holds
            // one of the cooperative pool's few threads for the length of the hash.
            let fileHash = self.fileHash
            hash = try await onHashQueue { try fileHash(archive) }
        } catch {
            log("Publisher: the archive couldn't be hashed")
            throw IrohPublishError.notAccepted
        }
        try Task.checkCancellation()
        guard CatalogField.isLowercaseHexDigest(hash) else { throw IrohPublishError.notAccepted }
        let manifest = try await manifest(of: archive)
        // The item is the TDF, so its Policy ID is the contentID: read from the bytes the publication lists.
        guard let policyID = CatalogContentID.policyUUID(ofManifestJSON: manifest) else {
            log("Publisher: the archive's manifest gives no Policy ID; nothing sent")
            throw IrohPublishError.invalidPolicyID
        }
        let fileKey = CatalogContentID.fileKey(forRecordingFileName: recordingFileName)
        let publication = CatalogPublication(
            contentID: policyID,
            payloadHash: hash,
            payloadSize: UInt64(size),
            title: Self.catalogTitle(title, fallback: fallbackTitle, untitled: untitled),
            publishedAt: now(),
            recordingManifest: manifest,
            replacing: CatalogContentID.replacementCandidates(
                publishing: policyID, fileName: recordingFileName,
                recordedForFile: published.contentIDs(sub: sub, ofFile: fileKey)),
            recordingKey: fileKey)

        let before = published.snapshot()
        let prepared = try await prepareUpload(of: publication, for: sub, isRetry: false,
                                               requiredStoredAudience: requiredStoredAudience,
                                               requiredNewAudience: requiredNewAudience, phase: phase)

        // The catalog already lists these bytes, and the node reports it still holds them, as it does after a push:
        // there is nothing to send. Anything else uploads.
        if prepared.isAlreadyListed, await blob(hash) == .held(size) {
            log("Publisher: the catalog lists this archive and the node holds it; nothing uploaded")
            published.noteUpload(sub: sub, payloadHash: hash, contentID: policyID, fileKey: fileKey,
                                 base: prepared.listedBefore.map { ($0, before) })
        } else {
            try await upload(archive, of: publication, for: prepared, since: before, to: address, on: local, phase: phase,
                             onUploaded: onUploaded)
        }
        return try await save(prepared, for: publication, phase: phase)
    }

    /// The checks of a listing that need nothing of the archive, before anything is sent to the node: what the token
    /// says of the entitlement, and the audience the catalog is sealed for.
    private func checkListing(token: String, of account: String) async throws {
        // The node would refuse the session with this same error, after the creator signed a prompt.
        guard !Self.lacksPublishEntitlement(token: token, publishEntitlement: publishEntitlement) else {
            log("Publisher: the token lacks the publishing entitlement; nothing sent")
            throw IrohPublishError.entitlementRequired
        }
        do {
            _ = try await catalog.audience(sub: account)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            log("Publisher: the catalog has no audience to be sealed for; nothing sent")
            throw Self.audienceRefusal(error) ?? IrohPublishError.noAudience
        }
    }

    /// After a commit: records, for the account that published, the contentID the update resolved to (read now,
    /// since a commit's re-run resolves again) with its link to the recording's file, and forgets the
    /// contentIDs the update dropped.
    private func record(_ prepared: PreparedCatalogUpdate, for publication: CatalogPublication) -> PublishedEntry {
        let listing = prepared.listing ?? CatalogListingResult(contentID: publication.contentID)
        for contentID in listing.replaced { published.replace(sub: prepared.sub, contentID: contentID) }
        published.record(sub: prepared.sub, contentID: listing.contentID, payloadHash: publication.payloadHash,
                         fileKey: publication.recordingKey)
        return PublishedEntry(publication: publication, sub: prepared.sub, contentID: listing.contentID,
                              replaced: listing.replaced)
    }

    /// The refusal of a listing whose creator chose everyone on Arkavo without the platform's permit; nil for
    /// any other error.
    private static func audienceRefusal(_ error: any Error) -> IrohPublishError? {
        switch error as? CatalogTagError {
        case .everyoneNotPermitted: .everyoneNotPermitted
        case .everyoneUnchecked: .everyoneUnchecked
        default: nil
        }
    }

    /// The title an entry's metadata carries: `title` trimmed and cut at a character boundary to 512 UTF-8
    /// bytes, else `fallback` the same way, else `untitled`, so it is never empty.
    static func catalogTitle(_ title: String, fallback: String, untitled: String) -> String {
        for candidate in [title, fallback] {
            if let cut = CatalogField.truncatedTitle(candidate.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return cut
            }
        }
        return untitled
    }

    /// Commits a kept prepared update again with the current token, then records what it lists as published by the
    /// signed-in account. It doesn't ask whether the node holds the archive: after `.ingestUnconfirmed` use
    /// `list(_:requiredStoredAudience:requiredNewAudience:phase:)`, which does. Throws a
    /// `CatalogCommitFailure` that keeps the update unless it is spent. An update that lists nothing, a removal, a rename or
    /// a profile, is `CatalogTagService.commit(_:phase:)`'s: here it is `.notAccepted`, with nothing sent. An update
    /// whose archive isn't the recording's newest one any more, or whose recording was removed since, is
    /// `.newerArchiveUploaded` or `.removedSinceUpload`, here and in the other retries.
    @discardableResult
    public func commit(_ prepared: PreparedCatalogUpdate, phase: @escaping PhaseHandler = { _ in }) async throws
        -> PublishedEntry {
        guard let publication = prepared.change.publication else {
            log("Publisher: the update lists no recording; nothing sent")
            throw IrohPublishError.notAccepted
        }
        guard await subject() != nil else {
            throw CatalogCommitFailure(publication: publication, prepared: prepared, error: .notSignedIn,
                                       account: prepared.sub)
        }
        settleNotes()
        if let refusal = staleness(of: publication.payloadHash, for: prepared.sub) { throw refusal }
        return try await save(prepared, for: publication, phase: phase)
    }

    /// Why a retry can't list an archive any more, by what this device noted since its upload; nil when it can, or when
    /// nothing was noted.
    private func staleness(of payloadHash: String, for account: String) -> IrohPublishError? {
        Self.staleness(of: payloadHash, for: account, in: published, log: log)
    }

    private static func staleness(of payloadHash: String, for account: String, in published: PublishedContentStore,
                                  log: PublishingLog) -> IrohPublishError? {
        switch published.archives(sub: account)[payloadHash]?.state {
        case .superseded:
            log("Publisher: a later archive of the recording was uploaded; this one isn't listed")
            return .newerArchiveUploaded
        case .removed:
            log("Publisher: the recording was removed since the upload; it isn't listed again")
            return .removedSinceUpload
        case .uploaded, .listed, .givenUp, nil: return nil
        }
    }

    private func save(_ prepared: PreparedCatalogUpdate, for publication: CatalogPublication,
                      phase: @escaping PhaseHandler) async throws -> PublishedEntry {
        await phase(.saving)
        do {
            try await catalog.commit(prepared, phase: { await phase(PublishPhase($0)) })
        } catch is CancellationError {
            throw CancellationError()
        } catch UploadRefusal.noted(let refusal) {
            throw refusal
        } catch UploadRefusal.app(let refusal) {
            log("Publisher: the app refused another signature; nothing saved")
            throw CatalogCommitFailure(publication: publication, prepared: prepared.isSpent ? nil : prepared,
                                       error: .notApproved, account: prepared.sub, refusal: refusal)
        } catch {
            log("Publisher: the catalog commit failed; the archive is on the node")
            throw CatalogCommitFailure(publication: publication, prepared: prepared.isSpent ? nil : prepared,
                                       error: IrohPublishError(catalogError: error, publication: publication),
                                       account: prepared.sub)
        }
        return record(prepared, for: publication)
    }

    /// Lists a pushed archive in the catalog of `account` and records it as published by it: the retry that signs
    /// again. A prepare, then a commit as its own job, so a failure at the commit throws a `CatalogCommitFailure` that
    /// keeps the signed update for the next retry; a failure at the prepare throws one with none, a signature that
    /// `approval` refuses (`.notApproved`) included.
    /// - Parameter account: The account that uploaded the archive (`CatalogCommitFailure.unlisted`). With another one signed
    ///   in it is `.notSignedIn`, when it starts and at any later step.
    /// - Parameter requiredStoredAudience: As for `publish`, and `requiredNewAudience` too.
    @discardableResult
    public func list(_ publication: CatalogPublication, for account: String,
                     requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                     requiredNewAudience: Set<CatalogAudience.Kind>?,
                     phase: @escaping PhaseHandler = { _ in }) async throws -> PublishedEntry {
        guard await subject() == account else {
            throw CatalogCommitFailure(publication: publication, prepared: nil, error: .notSignedIn, account: account)
        }
        settleNotes()
        if let refusal = staleness(of: publication.payloadHash, for: account) { throw refusal }
        return try await prepareAndCommit(publication, for: account, requiredStoredAudience: requiredStoredAudience,
                                          requiredNewAudience: requiredNewAudience, phase: phase)
    }

    private func prepareAndCommit(_ publication: CatalogPublication, for account: String,
                                  requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                                  requiredNewAudience: Set<CatalogAudience.Kind>?,
                                  phase: @escaping PhaseHandler) async throws -> PublishedEntry {
        let prepared: PreparedCatalogUpdate
        do {
            prepared = try await prepare(publication, for: account, isRetry: true,
                                         requiredStoredAudience: requiredStoredAudience,
                                         requiredNewAudience: requiredNewAudience, phase: phase)
        } catch UploadRefusal.noted(let refusal) {
            throw refusal
        } catch UploadRefusal.app(let refusal) {
            log("Publisher: the app refused the signature; nothing listed")
            throw CatalogCommitFailure(publication: publication, prepared: nil, error: .notApproved, account: account,
                                       refusal: refusal)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log("Publisher: the catalog prepare failed")
            throw CatalogCommitFailure(publication: publication, prepared: nil,
                                       error: IrohPublishError(catalogError: error, publication: publication),
                                       account: account)
        }
        return try await commit(prepared, phase: phase)
    }

    /// Finishes a publish that uploaded its archive but didn't list it. Before the one prompt: the account has to be
    /// the one that uploaded it (`.notSignedIn`), no later archive of the recording was uploaded from this device
    /// (`.newerArchiveUploaded`) and the recording wasn't removed since (`.removedSinceUpload`), the node has to hold the
    /// archive (`.payloadNotIngested`: publish it again, but after `.ingestUnconfirmed` try this again later first), and a
    /// source has to have its manifest (`.missingManifest`),
    /// whose Policy ID is the value's (`.invalidPolicyID`). Then
    /// `list(_:for:requiredStoredAudience:requiredNewAudience:phase:)` of the publication. An archive that turns out to be
    /// listed already is not signed for again. One this device listed before is not listed anew: it was removed since, from
    /// another device. It is once the creator goes on from a catalog without it
    /// (`acceptStoredCatalog(_:unverified:outdated:)`): the archive is on the node, and isn't uploaded again.
    ///
    /// The value says which archive to list, and no more. Which entries of the recording's earlier archives go is found
    /// now, by what `PublishedContentStore` noted at the upload and has linked since. An archive it has no note of, as when
    /// the app's storage was lost, is listed as a recording of its own: it replaces nothing and is linked to no file.
    @discardableResult
    public func list(_ unlisted: UnlistedPublication, requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                     requiredNewAudience: Set<CatalogAudience.Kind>?,
                     phase: @escaping PhaseHandler = { _ in }) async throws -> PublishedEntry {
        await phase(.checking)
        guard let token = await tokenProvider(), CWTSubject.sub(fromToken: token) == unlisted.account else {
            throw IrohPublishError.notSignedIn
        }
        guard CatalogField.isLowercaseHexDigest(unlisted.payloadHash) else { throw IrohPublishError.payloadNotIngested }
        settleNotes()
        if let refusal = staleness(of: unlisted.payloadHash, for: unlisted.account) { throw refusal }
        let archives = published.archives(sub: unlisted.account)
        let noted = archives[unlisted.payloadHash]
        if noted == nil, let fileKey = unlisted.recordingKey, archives.values.contains(where: { $0.fileKey == fileKey }) {
            log("Publisher: this device uploaded another archive of the recording; this one isn't listed")
            throw IrohPublishError.newerArchiveUploaded
        }
        try await checkListing(token: token, of: unlisted.account)
        if expectedNodeID != nil { _ = try await nodeAddress() }
        switch await blob(unlisted.payloadHash) {
        case .held(let size) where size == Int64(exactly: unlisted.payloadSize): break
        case .held, .notHeld:
            log("Publisher: the node doesn't hold the archive to list; nothing signed")
            throw IrohPublishError.payloadNotIngested
        case .unanswered:
            try Task.checkCancellation()
            throw IrohPublishError.serviceUnreachable
        }
        let manifest: Data
        do {
            manifest = try await catalog.recordingManifest(for: unlisted.payloadHash, size: unlisted.payloadSize)
        } catch is CancellationError {
            throw CancellationError()
        } catch is URLError {
            throw IrohPublishError.serviceUnreachable
        } catch {
            throw IrohPublishError.missingManifest(title: unlisted.title)
        }
        guard CatalogContentID.policyUUID(ofManifestJSON: manifest)?.utf8.elementsEqual(unlisted.policyID.utf8) == true else {
            log("Publisher: the value's Policy ID isn't its archive's; nothing signed")
            throw IrohPublishError.invalidPolicyID
        }
        let publication = unlisted.publication(manifest: manifest, fileKey: noted?.fileKey, recordedForFile: noted?.fileKey.map {
            published.contentIDs(sub: unlisted.account, ofFile: $0)
        } ?? [])
        return try await prepareAndCommit(publication, for: unlisted.account, requiredStoredAudience: requiredStoredAudience,
                                          requiredNewAudience: requiredNewAudience, phase: phase)
    }

    /// Pushes a publication's archive again, then saves its catalog update: the retry after the node
    /// refused the catalog because the archive's push didn't finish there (`IrohPublishError.asksForUpload`). Without
    /// a kept update that can be sent, the publication is prepared afresh first, so the passkey prompt comes before
    /// the device token, the session and the push, as in a publish. The upload is the publish's
    /// own, with nothing skipped; then the update is committed. Throws as `publish` does.
    /// - Parameter account: The account that lists the archive (`CatalogCommitFailure.unlisted`). With another one signed in
    ///   it is `.notSignedIn`, and nothing is prepared or pushed.
    /// - Parameter kept: The update to send, or one that can't be sent any more; nil for none. One prepared for another
    ///   account than `account` is `.notSignedIn` too, and one for another publication than `publication` is `.notAccepted`,
    ///   with nothing pushed either.
    /// - Parameter requiredStoredAudience: As for `publish`, and `requiredNewAudience` too. A kept update has the ones it was
    ///   prepared with.
    @discardableResult
    public func uploadAgain(archive: URL, of publication: CatalogPublication, for account: String,
                            prepared kept: PreparedCatalogUpdate?,
                            requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                            requiredNewAudience: Set<CatalogAudience.Kind>?,
                            phase: @escaping PhaseHandler = { _ in },
                            onUploaded: @escaping @Sendable (UnlistedPublication) async -> Void = { _ in })
        async throws -> PublishedEntry {
        await phase(.checking)
        guard await subject() == account, kept?.sub ?? account == account else {
            log("Publisher: another account is signed in than the archive's or the kept update's; nothing prepared or pushed")
            throw IrohPublishError.notSignedIn
        }
        if let kept, kept.change.publication != publication {
            log("Publisher: the kept update lists something else than the publication; nothing prepared or pushed")
            throw IrohPublishError.notAccepted
        }
        settleNotes()
        if let refusal = staleness(of: publication.payloadHash, for: account) { throw refusal }
        // The archive must still be the one the publication names; the push's hash is checked against it too.
        guard let size = try? fileSize(archive), size == Int64(exactly: publication.payloadSize) else {
            log("Publisher: the archive is no longer the one the publication lists; nothing pushed")
            throw IrohPublishError.notAccepted
        }
        // Before the push: a kept update is held to the choice of everyone on Arkavo at its commit, which comes after
        // it. Any other want of an audience is the prepare's or the commit's to refuse.
        do {
            _ = try await catalog.audience(sub: account)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let refusal = Self.audienceRefusal(error) { throw refusal }
        }
        let address = try await nodeAddress()
        let local = try await node()
        let prepared: PreparedCatalogUpdate
        var before: PublishedContentStore.Snapshot?
        if let kept, !kept.isSpent {
            prepared = kept
        } else {
            before = published.snapshot()
            prepared = try await prepareUpload(of: publication, for: account, isRetry: true,
                                               requiredStoredAudience: requiredStoredAudience,
                                               requiredNewAudience: requiredNewAudience, phase: phase)
        }
        try await upload(archive, of: publication, for: prepared, since: before, to: address, on: local, phase: phase,
                         onUploaded: onUploaded)
        return try await commit(prepared, phase: phase)
    }

    /// Re-seals the catalog of `account` with another title for a listed contentID: one signed update, with no upload and no
    /// new protection, so it needs no iroh node and doesn't ask the app's `UploadApproving`. The entry keeps everything else
    /// it says, and the catalog who can open it. A token that lacks the publishing entitlement is refused before any request
    /// or prompt.
    /// - Parameter account: As for `remove(contentID:for:phase:)`.
    /// - Returns: `CatalogTagService.rename(contentID:title:for:phase:)`'s: false when nothing was changed, since the catalog
    ///   doesn't list the contentID any more or lists it under that title already. Read the catalog to tell which.
    @discardableResult
    public func rename(contentID: String, title: RecordingTitle, for account: String,
                       phase: @escaping CatalogTagService.PhaseHandler = { _ in }) async throws -> Bool {
        try await changeCatalog(of: account) {
            try await catalog.rename(contentID: contentID, title: title, for: account, phase: phase)
        }
    }

    /// Re-seals the catalog of `account` without the contentID and forgets the account's record of it. A token that lacks
    /// the publishing entitlement is refused before any request or prompt. The account's audience never stops it: the
    /// catalog keeps the attribute its envelope has.
    /// - Parameter account: The `sub` whose catalog the creator removes it from. With another one signed in it is
    ///   `.notSignedIn`, and nothing is read, signed or sent.
    public func remove(contentID: String, for account: String,
                       phase: @escaping CatalogTagService.PhaseHandler = { _ in }) async throws {
        try await changeCatalog(of: account) {
            try await catalog.remove(contentID: contentID, for: account, phase: phase)
        }
        published.forget(sub: account, contentID: contentID)
    }

    /// Makes a change to the catalog of `account` that uploads nothing.
    private func changeCatalog<Result: Sendable>(of account: String, _ change: () async throws -> Result) async throws -> Result {
        guard let token = await tokenProvider(), CWTSubject.sub(fromToken: token) == account else {
            throw IrohPublishError.notSignedIn
        }
        // The node checks the same entitlement on the catalog update, after the creator signed a prompt.
        guard !Self.lacksPublishEntitlement(token: token, publishEntitlement: publishEntitlement) else {
            log("Publisher: the token lacks the publishing entitlement; the catalog is not changed")
            throw IrohPublishError.entitlementRequired
        }
        do {
            return try await change()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw IrohPublishError(catalogError: error)
        }
    }

    /// Empties the signed-in account's catalog before the account is deleted: every listed recording becomes a request
    /// to delete its stored copy. False when the account has no catalog or it lists nothing, with nothing signed or
    /// sent. An account that never published is asked nothing more than the pointer read: the entitlement is checked
    /// only once a catalog exists. The account's audience never stops it: the catalog keeps the attribute its envelope
    /// has.
    ///
    /// Call it for an account that is deleted next, and for no other: no other update of the account's catalog may follow it.
    /// It empties one that this device can't go on from otherwise (`.storedCatalogOutOfReach`) too.
    /// `CatalogTagService.removeAll(for:phase:)` empties the catalog of an account that stays.
    /// - Parameter account: The `sub` whose catalog to empty. A stored token of any other account is `.notSignedIn`:
    ///   the catalog of whoever signed in meanwhile is never touched.
    /// - Throws: `CatalogSessionUnknown` when the stored session can't be read, or is no longer this account's once
    ///   the first read found it: neither says the account has nothing to clear.
    public func clearCatalog(of account: String,
                             phase: @escaping CatalogTagService.PhaseHandler = { _ in }) async throws -> Bool {
        let token: String
        switch await sessionToken() {
        case .unreadable:
            log("Publisher: the stored session can't be read just now; nothing is known about the catalog")
            throw CatalogSessionUnknown()
        case .none:
            throw IrohPublishError.notSignedIn
        case .value(let stored):
            guard CWTSubject.sub(fromToken: stored) == account else { throw IrohPublishError.notSignedIn }
            token = stored
        }
        let exists: Bool
        do {
            exists = try await catalog.hasCatalog(for: account)
        } catch {
            throw Self.clearingFailure(error)
        }
        guard exists else { return false }
        guard !Self.lacksPublishEntitlement(token: token, publishEntitlement: publishEntitlement) else {
            log("Publisher: the token lacks the publishing entitlement; the catalog is not emptied")
            throw IrohPublishError.entitlementRequired
        }
        let cleared: Bool
        do {
            cleared = try await catalog.removeAll(for: account, endsAccount: true, phase: phase)
        } catch {
            throw Self.clearingFailure(error)
        }
        if cleared { published.forgetAll(sub: account) }
        return cleared
    }

    private static func clearingFailure(_ error: any Error) -> any Error {
        if error is CancellationError { return error }
        if case CatalogTagError.notAuthenticated = error { return CatalogSessionUnknown() }
        return IrohPublishError(catalogError: error)
    }

    /// The signed-in account's live catalog: `CatalogTagService.readLiveCatalog(onPointer:)`, with the bearer token and
    /// no prompt, every entry with its opened metadata. It needs no iroh node. It throws what that throws:
    /// `IrohPublishError(catalogError:publication:)` maps it.
    ///
    /// What this device keeps of the account's publishes follows the catalog that was read: a recording another device
    /// removed is no longer one published from here (`isPublished(contentID:)`), and `list` doesn't list it again. What was
    /// published or removed here while the catalog was read stays as it is.
    /// - Parameter onPointer: Called with the envelope hash the pointer names, before anything is opened.
    public func liveCatalog(onPointer: @escaping @Sendable (_ envelopeHash: String) async -> Void = { _ in })
        async throws -> LiveCatalog {
        settleNotes()
        let before = published.snapshot()
        let live = try await catalog.readLiveCatalog(onPointer: onPointer)
        published.reconcile(sub: live.owner, listed: Set(live.entries.map(\.contentID)), since: before)
        return live
    }

    /// Goes on from a stored catalog that was refused (`CatalogTagError.storedCatalogRefused`), as one job: from the one the
    /// node has, or after `.missing` without any. Ask the creator first and say which it is. Nothing is signed or sent; the
    /// next read shows that catalog, and the next update is merged onto it.
    ///
    /// It is for what was refused and nothing else: the account that was signed in, the very catalog the node had or its
    /// absence, and the same reason, each checked again now. Anything else is `.storedCatalogChanged`, or
    /// `.notAuthenticated` for another account, and nothing is accepted.
    ///
    /// An older catalog, or none, may lack what this device listed since. The archives are on the node, so
    /// `list(_:requiredStoredAudience:requiredNewAudience:phase:)` can list one again with no upload. What the accepted
    /// catalog lists is listed as ever, and is one that was removed once it is gone from there. So an older catalog is opened
    /// first: one that won't open is `.catalogUnreadable`, or `.catalogNeedsNewerApp`, and isn't accepted.
    ///
    /// It throws a `CatalogTagError`, as `liveCatalog(onPointer:)` does: `IrohPublishError(catalogError:publication:)` maps
    /// it.
    /// - Parameter unverified: Whether the creator was told that the catalog isn't shown to be theirs.
    /// - Parameter outdated: Whether the creator was told that the catalog is older than one this device knows of, so what
    ///   was listed since is lost, if anything was (`StoredCatalogRefusal.isNewestKnownEmpty`). Both have to be as
    ///   `refusal.kind` says, or the refusal is thrown again.
    public func acceptStoredCatalog(_ refusal: StoredCatalogRefusal, unverified: Bool, outdated: Bool) async throws {
        try await catalog.acceptStoredCatalog(refusal, unverified: unverified, outdated: outdated, note: { [published] listed in
            published.note(sub: refusal.sub, listed: listed, onceAccepted: refusal.answer)
        })
        settleNotes()
    }

    /// Makes what was noted for an accepted answer hold: right after the acceptance, and before anything goes by the notes,
    /// since the app can have ended between the two.
    private func settleNotes() {
        published.settle(isAccepted: { [catalog] sub, answer in catalog.goes(by: answer, sub: sub) })
    }

    /// Whether the signed-in account published the contentID from this device;
    /// false when signed out. `PublishedContentStore.isPublished(sub:contentID:)` says it without a token read.
    public func isPublished(contentID: String) async -> Bool {
        guard let sub = await subject() else { return false }
        return published.isPublished(sub: sub, contentID: contentID)
    }

    /// Every contentID the signed-in account published from this device, from one token read; empty when signed
    /// out.
    public func publishedContentIDs() async -> Set<String> {
        guard let sub = await subject() else { return [] }
        return published.contentIDs(sub: sub)
    }

    /// The links this device keeps for `sub` (`PublishedContentStore.links(sub:)`), with no token read.
    public func publishedLinks(sub: String) -> [String: String] {
        published.links(sub: sub)
    }

    /// Links a listed contentID to a recording's file for `sub`, before a re-protect gives the file another Policy ID.
    public func linkPublished(sub: String, contentID: String, recordingFileName: String) {
        published.link(sub: sub, contentID: contentID,
                       fileKey: CatalogContentID.fileKey(forRecordingFileName: recordingFileName))
    }

    /// The signed-in account's `sub`, from the injected token.
    private func subject() async -> String? {
        await tokenProvider().flatMap(CWTSubject.sub(fromToken:))
    }

    // MARK: - Steps

    /// Runs blocking file work on `hashQueue` and suspends until it returns.
    private func onHashQueue<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            Self.hashQueue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    /// The archive's `manifest.json`, read off the cooperative pool.
    private func manifest(of archive: URL) async throws -> Data {
        let recordingManifest = self.recordingManifest
        do {
            return try await onHashQueue { try recordingManifest(archive) }
        } catch {
            log("Publisher: the archive's manifest couldn't be read")
            throw IrohPublishError.catalogChecksFailed
        }
    }

    /// The catalog prepare of a listing for `account`, with `approval` asked right before the prompt, and before each one
    /// the update's commit needs. What it throws comes out as `UploadRefusal`. An archive the catalog already lists needs
    /// no signature, and isn't asked about here.
    ///
    /// Before `approval`, a retry's signature is held to what this device noted of the archive: one that isn't to be listed
    /// any more isn't signed for, and neither is one that was listed and isn't now. A removal took that from the catalog: an
    /// older catalog, or none, gets here only once the creator accepted it, and what was listed is noted as given up then.
    /// A publish lists its archive whatever became of it before, so its first signature isn't held to that. Those of its
    /// commit are, which come after the upload.
    private func prepare(_ publication: CatalogPublication, for account: String, isRetry: Bool,
                         requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                         requiredNewAudience: Set<CatalogAudience.Kind>?,
                         phase: @escaping PhaseHandler) async throws -> PreparedCatalogUpdate {
        let approval = self.approval
        let refusal = { [published, log] isListed in
            if let refusal = Self.staleness(of: publication.payloadHash, for: account, in: published, log: log) { return refusal }
            guard !isListed, published.archives(sub: account)[publication.payloadHash]?.state == .listed else { return nil }
            log("Publisher: the archive was listed, and the catalog doesn't list it any more; not listed again")
            return .removedSinceUpload
        } as @Sendable (_ isListed: Bool) -> IrohPublishError?
        let heldToNote = NoteHold(isRetry)
        defer { heldToNote.begin() }
        return try await catalog.prepare(.list(publication), for: account,
                                         requiredStoredAudience: requiredStoredAudience,
                                         requiredNewAudience: requiredNewAudience, check: { token, isListed in
            if heldToNote.isOn, let refusal = refusal(isListed) { throw UploadRefusal.noted(refusal) }
            do {
                try await approval.approve(manifestJSON: publication.recordingManifest, authToken: token)
            } catch {
                throw UploadRefusal.app(error)
            }
        }, phase: { step in
            // The update is saved later, by the commit.
            if step != .saving { await phase(PublishPhase(step)) }
        })
    }

    /// The catalog prepare of an archive that is uploaded next. `approval` is asked before the passkey prompt too, so a
    /// publish the upload would refuse never asks for a signature. Another account than `account` signed in by then is
    /// `.notSignedIn`.
    private func prepareUpload(of publication: CatalogPublication, for account: String, isRetry: Bool,
                               requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                               requiredNewAudience: Set<CatalogAudience.Kind>?,
                               phase: @escaping PhaseHandler) async throws -> PreparedCatalogUpdate {
        do {
            return try await prepare(publication, for: account, isRetry: isRetry,
                                     requiredStoredAudience: requiredStoredAudience,
                                     requiredNewAudience: requiredNewAudience, phase: phase)
        } catch let refusal as UploadRefusal {
            log("Publisher: the app refused the upload; nothing uploaded")
            throw refusal.reason
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log("Publisher: the catalog prepare failed; nothing uploaded")
            throw IrohPublishError(catalogError: error)
        }
    }

    /// The upload, after the prompt: `approval`; the device token for the token current then; the node's answer to
    /// whose the archive is, which refuses another account's before any session or push; the publish session; the push,
    /// whose hash must be the one taken before the prompt; ingest confirmation; and, on a node that records owners,
    /// the wait for it to record this account. A push of gigabytes can outlast the token it began with, so what follows
    /// it reads the session again; another account's, or none, ends it with nothing saved, in a `CatalogCommitFailure`
    /// that keeps `prepared`, since the archive is on the node.
    /// - Parameter before: What this device kept before `prepared` read the catalog; nil for a kept update, whose first
    ///   upload was noted with it.
    private func upload(_ archive: URL, of publication: CatalogPublication, for prepared: PreparedCatalogUpdate,
                        since before: PublishedContentStore.Snapshot?, to address: IrohNodeAddress,
                        on local: any PublishingNode, phase: PhaseHandler,
                        onUploaded: (UnlistedPublication) async -> Void) async throws {
        let hash = publication.payloadHash
        let account = prepared.sub
        let token = try await self.token(of: account)
        try Task.checkCancellation()
        // The archive is read again, since a retry can come long after the publish read it.
        try await approval.approve(manifestJSON: manifest(of: archive), authToken: token)
        try Task.checkCancellation()
        await phase(.uploading(sent: nil, total: Int64(clamping: publication.payloadSize)))
        // First: a first-time mint can take up to 15 s, which would leave a session timestamp taken before it stale.
        // The ownership read needs it too.
        let entityToken = await deviceToken(token)
        try Task.checkCancellation()
        switch await ownership(hash: hash, token: token, entityToken: entityToken) {
        case .owner(.anotherAccount):
            log("Publisher: another account owns this archive on the node; no session opened, nothing pushed")
            throw IrohPublishError.recordingBelongsToAnotherAccount(title: publication.title)
        case .unauthorized:
            log("Publisher: the node refused the token for the ownership read; no session opened, nothing pushed")
            throw IrohPublishError.signInExpired
        case .owner, .forbidden, .unanswered:
            // The session, the push and the catalog `PUT` decide.
            break
        }
        try Task.checkCancellation()
        let recordsOwners = try await openSession(on: local, token: token, entityToken: entityToken)

        let pushed: String
        do {
            pushed = try await local.push(fileURL: archive, to: address)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            log("Publisher: the push failed")
            throw try await uploadFailure(of: publication, account: account)
        }
        guard pushed == hash else {
            log("Publisher: the push returned another hash than the archive's")
            throw IrohPublishError.notAccepted
        }
        let listed = prepared.listedBefore
        published.noteUpload(sub: account, payloadHash: hash, contentID: publication.contentID, fileKey: publication.recordingKey,
                             base: before.flatMap { before in listed.map { ($0, before) } })
        await onUploaded(UnlistedPublication(publication, account: account))
        _ = try await tokenAfterPush(of: publication, for: prepared)
        await phase(.confirming)
        guard try await confirmIngest(hash: hash, size: Int64(clamping: publication.payloadSize)) else {
            let token = try await tokenAfterPush(of: publication, for: prepared)
            if let refusal = await ownerRefusal(of: publication, token: token) { throw refusal }
            log("Publisher: the node didn't confirm the pushed archive in time; nothing saved")
            throw CatalogCommitFailure(publication: publication, prepared: prepared, error: .ingestUnconfirmed, account: account)
        }
        if recordsOwners { try await confirmOwner(of: publication, token: tokenAfterPush(of: publication, for: prepared)) }
    }

    /// Why the node didn't take a push. An iroh refusal carries no reason, so the node is asked whose the recording is.
    /// The session is read again, and the device token asked for again: a push can outlast the ones the upload began
    /// with.
    private func uploadFailure(of publication: CatalogPublication, account: String) async throws -> IrohPublishError {
        let token = try await self.token(of: account)
        return await ownerRefusal(of: publication, token: token) ?? .notAccepted
    }

    /// The refusal of an archive that another account owns on the node; nil when the node doesn't say so.
    private func ownerRefusal(of publication: CatalogPublication, token: String) async -> IrohPublishError? {
        let entityToken = await deviceToken(token)
        guard case .owner(.anotherAccount) = await ownership(hash: publication.payloadHash, token: token,
                                                             entityToken: entityToken) else {
            return nil
        }
        log("Publisher: another account owns this archive on the node")
        return .recordingBelongsToAnotherAccount(title: publication.title)
    }

    /// The token of now for what follows a push.
    private func tokenAfterPush(of publication: CatalogPublication, for prepared: PreparedCatalogUpdate) async throws -> String {
        do {
            return try await token(of: prepared.sub)
        } catch {
            throw CatalogCommitFailure(publication: publication, prepared: prepared, error: .notSignedIn,
                                       account: prepared.sub)
        }
    }

    /// The stored token, read now, which has to be the account's still.
    private func token(of account: String) async throws -> String {
        guard let token = await tokenProvider(), CWTSubject.sub(fromToken: token) == account else {
            log("Publisher: the session is no longer the publishing account's; nothing saved")
            throw IrohPublishError.notSignedIn
        }
        return token
    }

    /// Where the node is. One that isn't the expected node is refused.
    private func nodeAddress() async throws -> IrohNodeAddress {
        let (data, response) = try await send(URLRequest(url: serviceURL.appendingPathComponent("node")))
        guard response.statusCode == 200,
              let address = try? JSONDecoder().decode(IrohNodeAddress.self, from: data),
              CatalogField.isLowercaseHexDigest(address.endpointId) else {
            throw IrohPublishError.serviceUnreachable
        }
        if let expectedNodeID, !address.endpointId.utf8.elementsEqual(expectedNodeID.utf8) {
            log("Publisher: the service names another node than the expected one; nothing sent")
            throw IrohPublishError.unexpectedNode
        }
        return address
    }

    /// Opens the publish session. Returns whether the node has publish sessions, and so records owners: false for a 404.
    /// - Parameter entityToken: The device token minted for `token` before this call: the timestamp below is
    ///   taken after the mint.
    private func openSession(on local: any PublishingNode, token: String, entityToken: String?) async throws -> Bool {
        let endpointID: String
        let signature: Data
        let timestamp = Int64(now().timeIntervalSince1970.rounded(.down))
        do {
            endpointID = try await local.endpointID()
            let message = "tdf-iroh-s3 publish-session v1\n\(endpointID)\n\(blake3(Data(token.utf8)))\n\(timestamp)"
            signature = try await local.sign(Data(message.utf8))
        } catch {
            if Task.isCancelled { throw CancellationError() }
            log("Publisher: the local node couldn't sign for the session")
            throw IrohPublishError.nodeDidNotStart
        }
        var request = URLRequest(url: serviceURL.appendingPathComponent("publish/sessions"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setDeviceToken(entityToken)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "endpointId": endpointID,
            "timestamp": timestamp,
            "signature": signature.map { String(format: "%02x", $0) }.joined(),
        ], options: [.sortedKeys])
        let (data, response) = try await send(request)
        switch response.statusCode {
        case 200...299: return true
        case 404: return false  // a node without publish sessions, which records no owners
        default:
            switch CatalogTagService.failure(response.statusCode, data) {
            case .httpFailure(let status, let message): throw IrohPublishError.from(status: status, message: message)
            case .publishingNotPermitted(let reason): throw IrohPublishError.notPermitted(reason)
            default: throw IrohPublishError.notAccepted
            }
        }
    }

    /// Polls `GET /blobs/<hash>` until the node reports the archive's size, the last time at `ingestTimeout`. False when it
    /// hasn't by then. Bounded as `confirmOwner` is: by the waits summed, and by the clock.
    private func confirmIngest(hash: String, size: Int64) async throws -> Bool {
        let start = now()
        var waited: TimeInterval = 0
        var attempt = 0
        while true {
            if await blob(hash) == .held(size) { return true }
            try Task.checkCancellation()
            let left = ingestTimeout - max(waited, now().timeIntervalSince(start))
            guard left > 0 else { return false }
            let delay = min(left, Self.ingestPollDelays[min(attempt, Self.ingestPollDelays.count - 1)])
            try await sleep(delay)
            waited += delay
            attempt += 1
        }
    }

    /// After a push to a node that records owners, once its ingest is confirmed, asks `GET /publish/recordings/<hash>` every
    /// `ownerPollDelay` until the node says this account owns the archive, the last time at `ownerTimeout`.
    /// `another account` ends the publish. A request that fails and any answer that is not one count as
    /// `none`: the node may answer the next read. A 401 or a 403 ends the wait at once, since the next read would meet
    /// the same refusal. When the wait ends without `you` the catalog is sent all the same, and the node's own refusal
    /// says whether the archive must be pushed again.
    private func confirmOwner(of publication: CatalogPublication, token: String) async throws {
        let hash = publication.payloadHash
        // Asked once for the whole wait, not for each read. Asked again here, since a push can outlast the device
        // token the upload began with.
        let entityToken = await deviceToken(token)
        // Bounded twice: by the waits summed, which holds whatever the clock does, and by the clock, which counts the
        // time the reads themselves take (each gives up after `ownershipReadTimeout` without data). The clock is read
        // as a read is sent, so the last one is sent at the bound or after it, never before.
        let start = now()
        var waited: TimeInterval = 0
        while true {
            try Task.checkCancellation()
            let asked = now()
            switch await ownership(hash: hash, token: token, entityToken: entityToken) {
            case .owner(.you):
                return
            case .owner(.anotherAccount):
                log("Publisher: another account owns this archive on the node; nothing saved")
                throw IrohPublishError.recordingBelongsToAnotherAccount(title: publication.title)
            case .unauthorized, .forbidden:
                log("Publisher: the node refused the ownership read of the pushed archive; the catalog update decides")
                return
            case .owner(.nobody), .unanswered:
                break
            }
            guard waited < Self.ownerTimeout, asked.timeIntervalSince(start) < Self.ownerTimeout else {
                log("Publisher: the node recorded no owner for the pushed archive in time; the catalog update decides")
                return
            }
            try await sleep(Self.ownerPollDelay)
            waited += Self.ownerPollDelay
        }
    }

    /// What an ownership read came to.
    private enum OwnershipAnswer {
        case owner(RecordingOwner)
        /// A 401: the node refuses the token, as it would on the catalog `PUT`.
        case unauthorized
        /// A 403: the node refuses the request, as it would the session and the catalog `PUT`.
        case forbidden
        /// No usable answer: a request that fails, a 5xx, a node without the route, or any other status or body.
        case unanswered
    }

    /// `GET /publish/recordings/<hash>` with the bearer token, and the device token when there is one, past
    /// the URL cache.
    private func ownership(hash: String, token: String, entityToken: String?) async -> OwnershipAnswer {
        struct Body: Decodable {
            let hash: String
            let owner: RecordingOwner
        }
        var request = URLRequest(url: serviceURL.appendingPathComponent("publish/recordings/\(hash)"))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setDeviceToken(entityToken)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = Self.ownershipReadTimeout
        guard let (data, response) = try? await transport.send(request, within: .small) else { return .unanswered }
        switch response.statusCode {
        case 401: return .unauthorized
        case 403: return .forbidden
        case 200:
            guard let body = try? JSONDecoder().decode(Body.self, from: data), body.hash == hash else { return .unanswered }
            return .owner(body.owner)
        default: return .unanswered
        }
    }

    /// What the node says of a blob.
    private enum BlobAnswer: Equatable {
        /// It holds the blob, with this size.
        case held(Int64)
        /// A 404, and nothing else: the archive has to be uploaded again.
        case notHeld
        /// No usable answer: a request that fails, any other status, or an unusable body.
        case unanswered
    }

    /// What the node says of the blob `hash`, asked past the URL cache: a skipped upload rests on what the node
    /// holds now, never on an earlier answer.
    private func blob(_ hash: String) async -> BlobAnswer {
        struct BlobStatus: Decodable { let hash: String; let size: Int64 }
        var request = URLRequest(url: serviceURL.appendingPathComponent("blobs/\(hash)"))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await transport.send(request, within: .small) else { return .unanswered }
        if response.statusCode == 404 { return .notHeld }
        guard response.statusCode == 200, let status = try? JSONDecoder().decode(BlobStatus.self, from: data),
              status.hash == hash else { return .unanswered }
        return .held(status.size)
    }

    /// Sends a request; a transport failure means the node is unreachable.
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request, within: .small)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw IrohPublishError.serviceUnreachable
        }
    }

    // MARK: - Archive fields

    /// The policy attribute strings in a FairPlay archive's manifest (encryptionInformation.policy → base64 → JSON →
    /// body.dataAttributes).
    public static func attributeFQNs(fromTDF tdfURL: URL) throws -> [String] {
        let manifest = try ProtectedArchiveReader.extractManifest(from: tdfURL)
        guard let enc = manifest["encryptionInformation"] as? [String: Any],
              let policyB64 = enc["policy"] as? String,
              let policyData = Data(base64Encoded: policyB64),
              let policy = try JSONSerialization.jsonObject(with: policyData) as? [String: Any],
              let body = policy["body"] as? [String: Any],
              let attrs = body["dataAttributes"] as? [[String: Any]] else { return [] }
        return attrs.compactMap { $0["attribute"] as? String }
    }
}

/// Whether an update's signatures are held to what this device noted of its archive: from the start for a retry, and from the
/// end of its prepare for a publish.
private final class NoteHold: Sendable {
    private let holds: Mutex<Bool>

    init(_ isRetry: Bool) { holds = Mutex(isRetry) }

    var isOn: Bool { holds.withLock { $0 } }
    func begin() { holds.withLock { $0 = true } }
}

extension PublishPhase {
    init(_ step: CatalogUpdatePhase) {
        self = switch step {
        case .readingCatalog: .readingCatalog
        case .signing: .signing
        case .saving: .saving
        }
    }
}

/// `IrohPublisher.clearCatalog(of:)` could not tell whose session is stored: the read failed, or the session stopped
/// being the account's after the first read found it.
public struct CatalogSessionUnknown: Error, Equatable {
    public init() {}
}

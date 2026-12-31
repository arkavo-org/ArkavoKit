import Foundation

/// Why a publish or a removal failed. Public cases only: what to tell a person is the app's.
public enum IrohPublishError: Error, Hashable {
    /// No session is stored, or it is another account's.
    case notSignedIn
    /// The local node couldn't sign for the publish session.
    case nodeDidNotStart
    /// `GET /node` names another node than the expected one. Refused before any prompt.
    case unexpectedNode
    /// Carries the largest archive allowed, in bytes.
    case tooLarge(Int64)
    case serviceUnreachable
    case signInExpired
    case entitlementRequired
    case suspended
    /// The node refused the request for the device (`PublishDenyReason.device`). A retry changes nothing.
    case deviceNotVerified
    case notAccepted
    /// The stored catalog couldn't be read, which can be for the moment (`CatalogTagError.catalogUnreadable`).
    case catalogUnreadable
    /// The stored catalog can't be verified as the creator's own, is older than one this device knows of, both, or is gone
    /// (`CatalogTagError.storedCatalogRefused`). `IrohPublisher.acceptStoredCatalog(_:unverified:outdated:)` takes the
    /// refusal to go on from it.
    case storedCatalogRefused(StoredCatalogRefusal)
    /// This device can't go on from the stored catalog until that verifies or another device saves one
    /// (`CatalogTagError.storedCatalogOutOfReach`). Another try says the same.
    case storedCatalogOutOfReach(StoredCatalogRefusal.Kind)
    /// The stored catalog isn't the one the creator accepted any more (`CatalogTagError.storedCatalogChanged`).
    case storedCatalogChanged
    /// The stored catalog is for another audience than the caller allows (`CatalogTagError.storedAudienceMismatch`).
    case storedAudienceMismatch(StoredCatalogAudience.Kind)
    /// The catalog would be sealed for another audience than the caller allows (`CatalogTagError.newAudienceMismatch`).
    case newAudienceMismatch(CatalogAudience.Kind)
    /// A newer app wrote the catalog in a way this version must not change. Only an update of the app
    /// clears it.
    case catalogNeedsNewerApp
    /// The stored profile can't be read by this version, and isn't replaced (`CatalogTagError.unsupportedProfile`).
    case unsupportedProfile
    /// A field of the profile to set breaks its rules (`CatalogTagError.invalidProfile`).
    case invalidProfile
    /// Another device changed the profile since it was read (`CatalogTagError.profileChanged`).
    case profileChanged
    case catalogFull
    /// The catalog has no room left, whatever the number of entries.
    case catalogTooLarge
    /// The creator dismissed the passkey sheet; nothing was changed.
    case signingCancelled
    case signingFailed
    case wrongPasskey
    case passkeyNotAccepted
    case identityUnreachable
    /// The catalog's second 409 or 412: another device saved it while this one was saving.
    case catalogConflict
    /// The catalog update was sent and no answer came. It may have been saved: read the catalog to find out. A
    /// `CatalogCommitFailure` with this error keeps its update, and committing that again reads the catalog first.
    case outcomeUnknown
    /// The sign-in gives the catalog no audience to be sealed for.
    case noAudience
    /// The node's 403 `not entitled to catalog`.
    case notEntitledToCatalog
    /// The creator's own envelope won't open, so nothing was merged.
    case catalogUnopenable
    /// A rename alone: the catalog is fine, but what this one entry says of its recording won't open or can't be read whole by
    /// this version, so its title wasn't changed. Every other entry can still be changed, and this one can be removed.
    case entryUnopenable
    /// A recording's policy lacks the campaign the catalog is sealed for. Carries the recording's title, nil when it
    /// can't be read; `listed` when the catalog already lists it.
    case recordingLacksCampaign(title: String?, listed: Bool = false)
    /// A recording wasn't protected for the creator's own account, which the catalog of a creator with no Patreon
    /// campaign is sealed for. Carries the recording's title; `listed` as above.
    case recordingLacksCreatorAttribute(title: String?, listed: Bool = false)
    /// A recording wasn't protected for the account's purchase attribute, which the catalog is sealed for. Carries the
    /// recording's title; `listed` as above.
    case recordingLacksPurchaseAttribute(title: String?, listed: Bool = false)
    /// A recording wasn't protected for everyone on Arkavo, which the catalog is sealed for when the creator chose
    /// everyone on Arkavo. Carries the recording's title; `listed` as above.
    case recordingLacksEveryoneAttribute(title: String?, listed: Bool = false)
    /// The same while the creator picks free or paid for each recording. `joinsAsPaid`: a listed one that needs no
    /// removal, since protected again as paid it joins the opening of its catalog.
    case recordingPredatesEveryoneCatalog(title: String?, listed: Bool = false, joinsAsPaid: Bool = false)
    /// The catalog lists recordings and is open to everyone on Arkavo, the platform permits that, and the creator
    /// hasn't chosen on this device: publishing here would close it, so nothing was changed.
    case catalogOpenToEveryone
    /// The account may not publish for everyone on Arkavo: the node refused a catalog sealed for that audience, or the
    /// creator chose it and the platform denied it before anything was sealed or sent. The same catalog sent again
    /// meets the same refusal.
    case everyoneNotPermitted
    /// The creator chose everyone on Arkavo and the platform gave no answer on whether the account may.
    /// Refused before any prompt or upload, and never listed for another audience instead. The same with no choice on
    /// this device when publishing would close a catalog that is open to everyone.
    case everyoneUnchecked
    /// No source has the manifest of a listed recording (`CatalogManifestStore`). Carries the recording's title.
    case missingManifest(title: String?)
    /// Any other refusal of the local check.
    case catalogChecksFailed
    /// The archive's key isn't wrapped with ML-KEM-1024: it must be protected again before it is published.
    case obsoleteEncryption
    /// The policy of the archive has no `arkavo:` member, and ArkavoMediaKit's FairPlay packaging adds some to each
    /// recording's: protect the recording with that packaging. Refused before any prompt or upload.
    case recordingNotPackaged
    /// `count` entries in the catalog have obsolete crypto, and this publish clears none of them.
    case obsoleteCryptoListed(count: Int)
    /// The archive can't be listed under its Policy ID: its manifest gives none, or the catalog lists that
    /// Policy ID with another payload. Refused before any prompt or upload.
    case invalidPolicyID
    /// The node refused the catalog over the Policy ID of the entry this publish lists
    /// (`CatalogContentID.nodeRefusedEntry`), after the upload. Saving the same entry again can't succeed.
    case policyIDRefused
    /// The node refused the catalog over an entry the operation didn't list: its Policy ID, or a payload the node
    /// doesn't hold. Another recording's, at a publish, and any entry's at a removal. The recording the creator acted
    /// on is not at fault, and sending the same catalog again can't succeed.
    case otherEntryRefused
    /// The catalog's own check found that an entry the catalog already lists, other than the one being published,
    /// breaks a Policy ID rule, before anything was signed. `title` is the app's title of that
    /// entry's recording, or nil when the recording is not on this device. Removing that entry is what clears it.
    case listedEntryRefused(title: String?)
    /// The node refused the catalog because it doesn't hold the archive this publish lists
    /// (`CatalogContentID.nodeUningestedPayload`), or doesn't hold the one to finish listing. Publishing again
    /// uploads the archive. After an `.ingestUnconfirmed` don't do that at once, but try `IrohPublisher.list` again later: the
    /// node can still be at work on the archive, and its answer is the same for one it hasn't finished, one it didn't take and
    /// one it no longer has.
    case payloadNotIngested
    /// The archive was pushed, and the node hadn't confirmed it when the wait was over (`IrohPublisher`'s `ingestTimeout`).
    /// This is no refusal: the node can still be checking the archive. It can also have refused it, since it answers both the
    /// same way, and this can't say which. A `CatalogCommitFailure` alone has it. Nothing was saved. The retry is
    /// `IrohPublisher.list(_:requiredStoredAudience:requiredNewAudience:phase:)` with the failure's `unlisted`, some time
    /// later: once the node holds the archive it lists it with no other upload. Don't commit the failure's `prepared` before
    /// that, and don't upload the archive again meanwhile.
    case ingestUnconfirmed
    /// A retry, or a listing finished later, is of an archive that isn't the recording's newest one: this device uploaded
    /// another archive of it since, which is the one to list. Nothing is signed, and there is nothing to keep for later.
    case newerArchiveUploaded
    /// A retry, or a listing finished later, is of a recording that was removed from the catalog since. Nothing is signed,
    /// and there is nothing to keep for later: publishing the recording again is what lists it again.
    case removedSinceUpload
    /// The app's own `UploadApproving` refused a signature that lists an archive the node has already. A
    /// `CatalogCommitFailure` alone has it, with what the app threw (`CatalogCommitFailure.refusal`).
    case notApproved
    /// Another Arkavo account owns the archive on the node: the node said so before the session or
    /// after a push, or refused the catalog over the entry this publish lists. Carries the recording's title. Nothing
    /// this account sends can list the archive.
    case recordingBelongsToAnotherAccount(title: String)
    /// The node refused the catalog because the archive this publish lists has no owner record: its push
    /// didn't finish on the node. Pushing the archive again claims it.
    case recordingHasNoOwner
    /// The node refused the catalog because it stored no manifest for the archive this publish lists, or one it can't
    /// read (`CatalogContentID.nodeUnstoredManifest`). Pushing the archive again writes it.
    case manifestNotStored
    /// The node's 403 `content is blocked`, which names no entry: the catalog lists something the node
    /// blocks. Sending the same catalog again can't succeed, and neither can an upload.
    case contentBlocked

    /// The node refused the catalog over something only a push of this publication's archive repairs: retry with
    /// `IrohPublisher.uploadAgain(archive:of:for:prepared:requiredStoredAudience:requiredNewAudience:phase:onUploaded:)`.
    public var asksForUpload: Bool {
        switch self {
        case .recordingHasNoOwner, .manifestNotStored: true
        default: false
        }
    }

    /// The failure for a node response other than success.
    static func from(status: Int, message: String) -> IrohPublishError {
        switch status {
        case 401: .signInExpired
        case 403 where message == "publishing entitlement required": .entitlementRequired
        case 403 where message == "publishing suspended": .suspended
        case 500...: .serviceUnreachable
        default: .notAccepted
        }
    }

    /// The failure for the node's 403 `publishing not permitted`, by the reason it gave.
    static func notPermitted(_ reason: PublishDenyReason) -> IrohPublishError {
        switch reason {
        case .creatorMembership: .entitlementRequired
        case .device: .deviceNotVerified
        case .denied: .notAccepted
        }
    }

    /// The failure for an error of a catalog read or update, as the publisher maps its own: one place to word an error,
    /// whether it came from `IrohPublisher.publish` or from `IrohPublisher.liveCatalog` and `CatalogTagService`, which
    /// throw a `CatalogTagError`. An `IrohPublishError` stays what it is, and a `CatalogCommitFailure` is its own `error`.
    /// Anything else, such as a `URLError` or a `CatalogSessionUnknown`, is `.serviceUnreachable`, so handle a
    /// `CancellationError`, which is no failure, and what the app's own `UploadApproving` or node threw, before this.
    /// - Parameter publication: What the operation lists, so a refusal of one entry says whether it is about this
    ///   recording; nil for a read, a removal, a profile or an acceptance, which list nothing.
    public init(catalogError error: any Error, publication: CatalogPublication? = nil) {
        if let own = error as? IrohPublishError ?? (error as? CatalogCommitFailure)?.error {
            self = own
            return
        }
        let listing = publication?.contentID
        let payloadHash = publication?.payloadHash
        switch error as? CatalogTagError {
        case .notAuthenticated: self = .notSignedIn
        case .catalogUnreadable: self = .catalogUnreadable
        case .storedCatalogRefused(let refusal): self = .storedCatalogRefused(refusal)
        case .storedCatalogOutOfReach(let kind): self = .storedCatalogOutOfReach(kind)
        case .storedCatalogChanged: self = .storedCatalogChanged
        case .storedAudienceMismatch(let stored): self = .storedAudienceMismatch(stored)
        case .newAudienceMismatch(let new): self = .newAudienceMismatch(new)
        case .catalogNeedsNewerApp: self = .catalogNeedsNewerApp
        case .unsupportedProfile: self = .unsupportedProfile
        case .invalidProfile: self = .invalidProfile
        case .profileChanged: self = .profileChanged
        case .catalogFull: self = .catalogFull
        case .catalogTooLarge: self = .catalogTooLarge
        // Only the catalog's exhausted conflict; `from(status:)` leaves other routes' 409s as they are.
        case .httpFailure(409, let message) where message.hasPrefix("seq must be greater than"): self = .catalogConflict
        case .httpFailure(let status, let message):
            // The node's refusals of one entry. The node checks every entry, so the one it names is blamed on this
            // recording only when it is the entry listed.
            if let refused = CatalogContentID.nodeRefusedEntry(status: status, message: message) {
                let isListedEntry = listing.map { refused.utf8.elementsEqual($0.utf8) } ?? false
                self = isListedEntry ? .policyIDRefused : .otherEntryRefused
            } else if let missing = CatalogContentID.nodeUningestedPayload(status: status, message: message) {
                let isListedPayload = payloadHash.map { missing.utf8.elementsEqual($0.utf8) } ?? false
                self = isListedPayload ? .payloadNotIngested : .otherEntryRefused
            } else if let missing = CatalogContentID.nodeUnstoredManifest(status: status, message: message) {
                let isListedPayload = payloadHash.map { missing.utf8.elementsEqual($0.utf8) } ?? false
                self = isListedPayload ? .manifestNotStored : .otherEntryRefused
            } else if status == 403, message == "content is blocked" {
                // It names no entry, so no recording is blamed.
                self = .contentBlocked
            } else {
                self = .from(status: status, message: message)
            }
        // The node's owner refusals name every entry they refuse. The recording being published is blamed
        // only when its entry is among them.
        case .recordingOwnedByAnotherAccount(let contentIDs):
            if let publication, Self.names(contentIDs, publication.contentID) {
                self = .recordingBelongsToAnotherAccount(title: publication.title)
            } else {
                self = .otherEntryRefused
            }
        case .recordingHasNoOwner(let contentIDs):
            self = Self.names(contentIDs, listing) ? .recordingHasNoOwner : .otherEntryRefused
        case .publishingNotPermitted(let reason): self = .notPermitted(reason)
        case .outcomeUnknown: self = .outcomeUnknown
        case .signingCancelled: self = .signingCancelled
        case .signingFailed: self = .signingFailed
        case .wrongPasskey: self = .wrongPasskey
        case .passkeyRefused: self = .passkeyNotAccepted
        case .tokenExpired: self = .signInExpired
        // The catalog moved again during the re-run's prompt, or the node's second 412: a conflict, as
        // the second 409 is.
        case .baseMoved: self = .catalogConflict
        case .identityUnavailable: self = .identityUnreachable
        case .noAudience: self = .noAudience
        case .notEntitledToCatalog: self = .notEntitledToCatalog
        case .catalogUnopenable: self = .catalogUnopenable
        case .entryUnopenable: self = .entryUnopenable
        case .recordingLacksCampaign(let title, let listed): self = .recordingLacksCampaign(title: title, listed: listed)
        case .recordingLacksCreatorAttribute(let title, let listed):
            self = .recordingLacksCreatorAttribute(title: title, listed: listed)
        case .recordingLacksPurchaseAttribute(let title, let listed):
            self = .recordingLacksPurchaseAttribute(title: title, listed: listed)
        case .recordingLacksEveryoneAttribute(let title, let listed):
            self = .recordingLacksEveryoneAttribute(title: title, listed: listed)
        case .recordingPredatesEveryoneCatalog(let title, let listed, let joinsAsPaid):
            self = .recordingPredatesEveryoneCatalog(title: title, listed: listed, joinsAsPaid: joinsAsPaid)
        case .catalogOpenToEveryone: self = .catalogOpenToEveryone
        case .everyoneNotPermitted: self = .everyoneNotPermitted
        case .everyoneUnchecked: self = .everyoneUnchecked
        case .missingManifest(_, let title): self = .missingManifest(title: title)
        case .unverifiable, .unsealable: self = .catalogChecksFailed
        case .obsoleteArchive: self = .obsoleteEncryption
        case .recordingNotPackaged: self = .recordingNotPackaged
        case .obsoleteCryptoListed(let count): self = .obsoleteCryptoListed(count: count)
        case .notPolicyID, .policyIDTaken: self = .invalidPolicyID
        case .listedEntryRefused(let title): self = .listedEntryRefused(title: title)
        case nil: self = .serviceUnreachable
        }
    }

    /// Whether the contentIDs a refusal names include `listing`, byte for byte.
    private static func names(_ contentIDs: [String], _ listing: String?) -> Bool {
        guard let listing else { return false }
        return contentIDs.contains { $0.utf8.elementsEqual(listing.utf8) }
    }
}

extension IrohPublishError {
    /// The case for a log line: never a title.
    public var description: String {
        switch self {
        case .notSignedIn: "notSignedIn"
        case .nodeDidNotStart: "nodeDidNotStart"
        case .unexpectedNode: "unexpectedNode"
        case .tooLarge(let maximum): "tooLarge(\(maximum))"
        case .serviceUnreachable: "serviceUnreachable"
        case .signInExpired: "signInExpired"
        case .entitlementRequired: "entitlementRequired"
        case .suspended: "suspended"
        case .deviceNotVerified: "deviceNotVerified"
        case .notAccepted: "notAccepted"
        case .catalogUnreadable: "catalogUnreadable"
        case .storedCatalogRefused(let refusal): "storedCatalogRefused(\(refusal))"
        case .storedCatalogOutOfReach(let kind): "storedCatalogOutOfReach(\(kind))"
        case .storedCatalogChanged: "storedCatalogChanged"
        case .storedAudienceMismatch(let stored): "storedAudienceMismatch(\(stored))"
        case .newAudienceMismatch(let new): "newAudienceMismatch(\(new))"
        case .catalogNeedsNewerApp: "catalogNeedsNewerApp"
        case .unsupportedProfile: "unsupportedProfile"
        case .invalidProfile: "invalidProfile"
        case .profileChanged: "profileChanged"
        case .catalogFull: "catalogFull"
        case .catalogTooLarge: "catalogTooLarge"
        case .signingCancelled: "signingCancelled"
        case .signingFailed: "signingFailed"
        case .wrongPasskey: "wrongPasskey"
        case .passkeyNotAccepted: "passkeyNotAccepted"
        case .identityUnreachable: "identityUnreachable"
        case .catalogConflict: "catalogConflict"
        case .outcomeUnknown: "outcomeUnknown"
        case .noAudience: "noAudience"
        case .notEntitledToCatalog: "notEntitledToCatalog"
        case .catalogUnopenable: "catalogUnopenable"
        case .entryUnopenable: "entryUnopenable"
        case .recordingLacksCampaign(_, let listed): "recordingLacksCampaign(listed: \(listed))"
        case .recordingLacksCreatorAttribute(_, let listed): "recordingLacksCreatorAttribute(listed: \(listed))"
        case .recordingLacksPurchaseAttribute(_, let listed): "recordingLacksPurchaseAttribute(listed: \(listed))"
        case .recordingLacksEveryoneAttribute(_, let listed): "recordingLacksEveryoneAttribute(listed: \(listed))"
        case .recordingPredatesEveryoneCatalog(_, let listed, let joinsAsPaid):
            "recordingPredatesEveryoneCatalog(listed: \(listed)\(joinsAsPaid ? ", joinsAsPaid" : ""))"
        case .catalogOpenToEveryone: "catalogOpenToEveryone"
        case .everyoneNotPermitted: "everyoneNotPermitted"
        case .everyoneUnchecked: "everyoneUnchecked"
        case .missingManifest: "missingManifest"
        case .catalogChecksFailed: "catalogChecksFailed"
        case .obsoleteEncryption: "obsoleteEncryption"
        case .recordingNotPackaged: "recordingNotPackaged"
        case .obsoleteCryptoListed(let count): "obsoleteCryptoListed(\(count))"
        case .invalidPolicyID: "invalidPolicyID"
        case .policyIDRefused: "policyIDRefused"
        case .otherEntryRefused: "otherEntryRefused"
        case .listedEntryRefused(let title): "listedEntryRefused(hasTitle: \(title != nil))"
        case .payloadNotIngested: "payloadNotIngested"
        case .ingestUnconfirmed: "ingestUnconfirmed"
        case .newerArchiveUploaded: "newerArchiveUploaded"
        case .removedSinceUpload: "removedSinceUpload"
        case .notApproved: "notApproved"
        case .recordingBelongsToAnotherAccount: "recordingBelongsToAnotherAccount"
        case .recordingHasNoOwner: "recordingHasNoOwner"
        case .manifestNotStored: "manifestNotStored"
        case .contentBlocked: "contentBlocked"
        }
    }
}

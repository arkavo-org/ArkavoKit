import ArkavoCatalog
import Foundation
import IrohSwift
import OpenTDFKit

/// Why the node refused a request: the `reason` of its 403 `publishing not permitted`.
public enum PublishDenyReason: Equatable, Sendable {
    /// `device`: the request names no device the node could verify.
    case device
    /// `creator_membership`: the account lacks the creator membership.
    case creatorMembership
    /// `denied`, no reason at all, or an unknown code.
    case denied

    init(code: String?) {
        switch code {
        case "device": self = .device
        case "creator_membership": self = .creatorMembership
        default: self = .denied
        }
    }
}

/// Why a catalog update or read failed. Public cases only: what to tell a person is the app's.
public enum CatalogTagError: Error, Equatable {
    case notAuthenticated      // no stored Arkavo token / no sub claim
    /// The pointer isn't one of the account's, or the envelope it names can't be fetched or isn't the one named. It can be
    /// for the moment: another read can succeed.
    case catalogUnreadable
    /// The stored catalog isn't one to go on from: it can't be verified, it is older than one this device knows of, both,
    /// or it is gone (`StoredCatalogRefusal.Kind`). Nothing is merged onto it or shown.
    /// `IrohPublisher.acceptStoredCatalog(_:unverified:outdated:)` takes the refusal and goes on from it on the creator's
    /// word.
    case storedCatalogRefused(StoredCatalogRefusal)
    /// This device can't go on from the stored catalog, on the creator's word either: the catalog isn't shown to be theirs,
    /// and its `seq` is further above the ones this device knows of than an update here goes. Another try says the same until
    /// the catalog verifies, or another device that can saves one. Nothing is shown, merged or signed. It is never the
    /// answer when the catalog or the identity service's keys can't be read for the moment.
    case storedCatalogOutOfReach(StoredCatalogRefusal.Kind)
    /// What the node has isn't what the refusal given to `IrohPublisher.acceptStoredCatalog(_:unverified:outdated:)`
    /// was about, or this device knows of a newer catalog since. Nothing is accepted: read the catalog again, and ask the
    /// creator about what that says.
    case storedCatalogChanged
    /// The stored catalog is sealed for another audience than the caller allows (`requiredStoredAudience`): nothing is
    /// sealed, signed or sent.
    case storedAudienceMismatch(StoredCatalogAudience.Kind)
    /// The update would be sealed for another audience than the caller allows (`requiredNewAudience`): nothing is sealed,
    /// signed or sent.
    case newAudienceMismatch(CatalogAudience.Kind)
    /// The catalog names, in `critical`, a key this version of ArkavoKit doesn't know: a newer app wrote it.
    /// Nothing is merged onto it, sealed or sent, so what it says is never lost.
    case catalogNeedsNewerApp
    case catalogFull
    /// The stored catalog has a profile this version of ArkavoKit can't read (`AccountProfileField.unsupported`), which
    /// `CatalogChange.setProfile` neither replaces nor removes. Nothing is sealed, signed or sent.
    case unsupportedProfile
    /// A field of the profile to set breaks its rules, so a reader would drop it. Nothing is sealed, signed or sent.
    case invalidProfile(AccountProfileIssue)
    /// The stored profile isn't the one the edit was based on (`CatalogChange.setProfile`): another device changed it
    /// since. Nothing is sealed, signed or sent. Read the catalog again, and make the edit to what it says.
    case profileChanged
    /// The document would pass `CreatorCatalog.maxEncodedBytes`, or its envelope or `PUT` body the node's limit,
    /// whatever the number of entries.
    case catalogTooLarge
    /// Status and the response's `error` field, or its body text.
    case httpFailure(Int, String)
    /// The passkey sheet was cancelled.
    case signingCancelled
    /// The passkey sheet or the credential listing failed, or the attestation was unusable.
    case signingFailed
    /// The passkey belongs to another account.
    case wrongPasskey
    /// The identity service or the node refused the passkey's attestation.
    case passkeyRefused
    /// The passkey token has expired.
    case tokenExpired
    /// The catalog moved again after the re-run's signature, so its bundle was not sent.
    case baseMoved
    /// The identity service couldn't be reached, or gave an answer that can't be used.
    case identityUnavailable
    /// The token gives the catalog no audience (`CatalogAudience.resolve`): a campaign id that is not numeric, or no
    /// campaign and a `sub` that can have no creator or purchase attribute.
    case noAudience
    /// `GET /v2/catalogs/<sub>` answered 403 `not entitled to catalog`.
    case notEntitledToCatalog
    /// The creator's own envelope won't open through the KAS, or its plaintext is not a document of the `sub`.
    case catalogUnopenable
    /// A rename alone: the catalog opened, and what this entry says of its recording can't be written again. It won't open, is
    /// another entry's, or isn't in the form this version reads, as when a newer app wrote it. Every other entry can still be
    /// changed, and this one can be removed.
    case entryUnopenable
    /// The update was sent and no answer came: the task was cancelled, or the connection was lost. The catalog may have
    /// been saved. Read it to find out, or commit the same prepared update again, which reads it first.
    case outcomeUnknown
    /// An entry's recording policy lacks the envelope's attribute (`CatalogPublicationError.lacksCatalogAttribute`),
    /// and the envelope is sealed for a Patreon campaign. `title` names the recording, nil when its metadata doesn't
    /// open; `listed` when the catalog already lists it, rather than it being the recording a publish lists.
    case recordingLacksCampaign(title: String?, listed: Bool = false)
    /// The same, when the envelope is sealed for the creator's own attribute.
    case recordingLacksCreatorAttribute(title: String?, listed: Bool = false)
    /// The same, when the envelope is sealed for the account's purchase attribute.
    case recordingLacksPurchaseAttribute(title: String?, listed: Bool = false)
    /// The same, when the envelope is sealed for the account's official attribute.
    case recordingLacksEveryoneAttribute(title: String?, listed: Bool = false)
    /// The same refusal while the creator picks free or paid for each recording (`paidInEveryoneCatalog`): the
    /// recording was protected before its catalog was open to everyone, and either choice makes it listable.
    /// `joinsAsPaid`: a listed one that needs no removal, since protected again as paid it joins the opening of its
    /// catalog.
    case recordingPredatesEveryoneCatalog(title: String?, listed: Bool = false, joinsAsPaid: Bool = false)
    /// The catalog lists recordings and is open to everyone on Arkavo, the platform permits that, and the creator
    /// hasn't chosen on this device: a listing here would close it to the viewers who can open it now, so nothing is
    /// sealed.
    case catalogOpenToEveryone
    /// The account may not publish for everyone on Arkavo: the node refused a catalog sealed for its official
    /// attribute, or the creator chose everyone on Arkavo and the platform denied it before anything was sealed.
    case everyoneNotPermitted
    /// The creator chose everyone on Arkavo and the platform gave no answer on whether the account may:
    /// nothing is sealed, for that audience or any other. The same with no choice on this device when a listing would
    /// close a catalog that is open to everyone.
    case everyoneUnchecked
    /// No source has the `manifest.json` of an entry's recording (`CatalogManifestStore`), so the catalog can't be
    /// checked. `title` names the recording, nil when its metadata doesn't open.
    case missingManifest(contentID: String, title: String?)
    /// `CatalogPublicationCheck` refused the catalog for another reason.
    case unverifiable(CatalogPublicationError)
    /// A recording's manifest can't give the metadata or the envelope a policy: unreadable, not exactly one KAS URL, a
    /// KAS other than the trusted one, or metadata over its size. Also a document that can't be written for a
    /// reason other than its size or its number of entries (`CatalogTagService.refusal(toWrite:)`).
    case unsealable
    /// The publication's archive has a key that isn't wrapped with ML-KEM-1024: it must be re-protected first.
    case obsoleteArchive
    /// The policy of the publication's archive has no `arkavo:` member, and ArkavoMediaKit's FairPlay packaging adds some to
    /// each recording's: protect the recording with that packaging.
    case recordingNotPackaged
    /// `count` listed entries have obsolete crypto, and this change clears none of them (`CatalogPublishGate`).
    case obsoleteCryptoListed(count: Int)
    /// The publication's UUID-shaped contentID is not the Policy ID of its own recording manifest: the node
    /// would refuse the catalog, so nothing is sealed or signed.
    case notPolicyID(contentID: String)
    /// The catalog lists the publication's Policy ID with another payload. A Policy ID names one TDF, so the
    /// entry is never given a higher version.
    case policyIDTaken(contentID: String)
    /// An entry the catalog already lists, other than the one being published, breaks a Policy ID rule of the check:
    /// its recording has no Policy ID, or its UUID-shaped contentID is not that Policy ID at version 1. The node would
    /// refuse the catalog, so nothing is signed. `title` is the app's title of that entry's recording
    /// (`CatalogManifestStore.title(of:policyID:)`), or nil when the recording is not on this device.
    case listedEntryRefused(title: String?)
    /// The node's 403 `recording belongs to another account` to a catalog `PUT`, with the contentIDs of the
    /// entries it refused.
    case recordingOwnedByAnotherAccount(contentIDs: [String])
    /// The node's 422 `recording has no owner: push it again` to a catalog `PUT`, with the contentIDs of the
    /// entries it refused.
    case recordingHasNoOwner(contentIDs: [String])
    /// The node's 403 `publishing not permitted`, with the reason it gave.
    case publishingNotPermitted(PublishDenyReason)
}

extension CatalogTagError {
    /// The case for a log line: never a title, an id or a server's words.
    public var description: String {
        switch self {
        case .notAuthenticated: "notAuthenticated"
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
        case .httpFailure(let status, _): "httpFailure(\(status))"
        case .signingCancelled: "signingCancelled"
        case .signingFailed: "signingFailed"
        case .wrongPasskey: "wrongPasskey"
        case .passkeyRefused: "passkeyRefused"
        case .tokenExpired: "tokenExpired"
        case .baseMoved: "baseMoved"
        case .identityUnavailable: "identityUnavailable"
        case .noAudience: "noAudience"
        case .notEntitledToCatalog: "notEntitledToCatalog"
        case .catalogUnopenable: "catalogUnopenable"
        case .entryUnopenable: "entryUnopenable"
        case .outcomeUnknown: "outcomeUnknown"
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
        case .unverifiable(let refusal): "unverifiable(\(refusal))"
        case .unsealable: "unsealable"
        case .obsoleteArchive: "obsoleteArchive"
        case .recordingNotPackaged: "recordingNotPackaged"
        case .obsoleteCryptoListed(let count): "obsoleteCryptoListed(\(count))"
        case .notPolicyID: "notPolicyID"
        case .policyIDTaken: "policyIDTaken"
        case .listedEntryRefused(let title): "listedEntryRefused(hasTitle: \(title != nil))"
        case .recordingOwnedByAnotherAccount: "recordingOwnedByAnotherAccount"
        case .recordingHasNoOwner: "recordingHasNoOwner"
        case .publishingNotPermitted(let reason): "publishingNotPermitted(\(reason))"
        }
    }
}

/// Where a catalog update is.
public enum CatalogUpdatePhase: Sendable, Equatable {
    /// Reading, merging, sealing and checking the catalog.
    case readingCatalog
    /// The passkey sheet may be up.
    case signing
    /// The signature is complete, and the update is being saved.
    case saving
}

/// What a publish lists: the intent, never an entry with a fixed version. Every prepare, a retry's
/// and a re-run's included, takes the version from its own read and builds the metadata from it.
public struct CatalogPublication: Sendable, Equatable {
    public let contentID: String
    /// BLAKE3 of the recording's TDF bytes, 64 lowercase hex characters.
    public let payloadHash: String
    public let payloadSize: UInt64
    /// 1–512 UTF-8 bytes (`CatalogField.truncatedTitle`), never empty.
    public let title: String
    public let publishedAt: Date
    /// The recording archive's `manifest.json`, exactly as stored in the archive whose BLAKE3 is `payloadHash`: the
    /// metadata's policy and KAS come from it, and the check reads it. Whoever makes a publication vouches for that.
    public let recordingManifest: Data
    /// The contentIDs of the recording's earlier archive (`CatalogContentID.replacementCandidates`): the
    /// prepare drops each one its base lists, in the update that lists this publication. Never `contentID` itself.
    public var replacing: [String]
    /// The recording file's file-name id (`CatalogContentID.fileKey(forRecordingFileName:)`), which this device links
    /// the listed contentID to once the update is saved; nil when the publication names no file.
    public var recordingKey: String?

    public init(contentID: String, payloadHash: String, payloadSize: UInt64, title: String, publishedAt: Date,
                recordingManifest: Data, replacing: [String] = [], recordingKey: String? = nil) {
        self.contentID = contentID
        self.payloadHash = payloadHash
        self.payloadSize = payloadSize
        self.title = title
        self.publishedAt = publishedAt
        self.recordingManifest = recordingManifest
        self.replacing = replacing
        self.recordingKey = recordingKey
    }
}

/// What a prepare resolved a publication to: the contentID the catalog lists the archive under,
/// which is another entry's when its payload was already listed, and the contentIDs the update drops for it.
public struct CatalogListingResult: Sendable, Equatable {
    public let contentID: String
    public var replaced: [String] = []
}

/// One change to the creator's catalog: list a publication, give a listed one another title, drop a contentID, or say who
/// the creator is.
public enum CatalogChange: Sendable, Equatable {
    case list(CatalogPublication)
    /// Another title for a listed contentID, with everything else of its entry as it is.
    case rename(contentID: String, title: RecordingTitle)
    case remove(contentID: String)
    /// Every entry, and the profile and any other key with them: the account is about to be deleted.
    case removeAll
    /// The catalog's profile, or none with nil. The recordings stay as they are, and so does who can open the catalog;
    /// without a catalog it makes one that lists nothing, for the audience a listing would have. To change a profile,
    /// change the fields of the one that was read (`LiveCatalog.profile`), which keeps what this version doesn't know of
    /// it.
    ///
    /// `basedOn` is the profile that was read, `.absent` for none. A stored one that is neither that nor what is to be set
    /// is another device's edit: `.profileChanged`, at the prepare and at each merge of the commit, so that edit is never
    /// overwritten unseen.
    ///
    /// **Some earlier readers refuse a whole catalog that has a profile**: see `CreatorCatalog.setProfile(_:)` before an
    /// app sets one.
    case setProfile(AccountProfile?, basedOn: AccountProfileField)

    /// A Publish or Update.
    public var isListing: Bool { publication != nil }

    /// What a listing lists; nil for any other change.
    public var publication: CatalogPublication? {
        if case .list(let publication) = self { return publication }
        return nil
    }

    /// It only takes content down.
    var isRemoval: Bool {
        switch self {
        case .remove, .removeAll: true
        case .list, .rename, .setProfile: false
        }
    }
}

/// A listed entry and its opened metadata. `metadata` is nil when it didn't open, didn't decode or isn't bound to the
/// entry.
public struct CatalogDisplayEntry: Sendable, Equatable {
    public let entry: ArkavoCatalog.CreatorCatalog.Entry
    public let metadata: CatalogEntryMetadata?
    /// What `CatalogItemInspector` found when the catalog loaded; empty when the entry isn't marked.
    public var conditions: Set<CatalogItemCondition>

    public init(entry: ArkavoCatalog.CreatorCatalog.Entry, metadata: CatalogEntryMetadata?,
                conditions: Set<CatalogItemCondition> = []) {
        self.entry = entry
        self.metadata = metadata
        self.conditions = conditions
    }

    /// The clear entry's contentID.
    public var contentID: String { entry.contentID }
}

/// The account's live catalog: the entries in document order, each with its opened metadata, and the envelope they came
/// from.
public struct LiveCatalog: Sendable, Equatable {
    /// The `sub` the document is owned by.
    public let owner: String
    /// The pointer's `catalogHash`, the BLAKE3 of the envelope's bytes; nil when there is no catalog (a 404).
    public let envelopeHash: String?
    /// The one attribute the stored envelope is sealed under (`CatalogTagService.envelopeAttribute(of:owner:)`): who
    /// the published catalog is for right now, whatever the account would seal a new listing for. Nil when there is
    /// no catalog, and when the envelope's policy isn't one attribute of its owner's.
    public let envelopeAttribute: String?
    /// What the creator says about the account.
    public let profile: AccountProfileField
    public let entries: [CatalogDisplayEntry]
    /// Nothing shows this catalog to be the account's: it is on show because the creator said to go on from it
    /// (`IrohPublisher.acceptStoredCatalog(_:unverified:outdated:)`). Say so beside it. Each read asks again, so it is
    /// false once the catalog verifies.
    public let isUnverified: Bool

    public init(owner: String, envelopeHash: String? = nil, envelopeAttribute: String? = nil,
                profile: AccountProfileField = .absent, entries: [CatalogDisplayEntry] = [], isUnverified: Bool = false) {
        self.owner = owner
        self.envelopeHash = envelopeHash
        self.envelopeAttribute = envelopeAttribute
        self.profile = profile
        self.entries = entries
        self.isUnverified = isUnverified
    }
}

/// Who the stored catalog is sealed for, whatever a new listing would be sealed for.
public enum StoredCatalogAudience: Equatable, Sendable {
    /// The account has no catalog.
    case noCatalog
    case sealed(CatalogAudience)
    /// The envelope isn't sealed under one attribute of its owner's.
    case unrecognized

    /// The audience without its attribute, for `requiredStoredAudience`.
    public enum Kind: Hashable, Sendable, CaseIterable {
        case noCatalog, everyone, campaign, creator, purchase, unrecognized
    }

    public var kind: Kind {
        switch self {
        case .noCatalog: .noCatalog
        case .sealed(.everyone): .everyone
        case .sealed(.campaign): .campaign
        case .sealed(.creator): .creator
        case .sealed(.purchase): .purchase
        case .unrecognized: .unrecognized
        }
    }
}

/// A catalog update prepared by
/// `CatalogTagService.prepare(_:for:requiredStoredAudience:requiredNewAudience:beforeSigning:phase:)` and saved by
/// `commit(_:phase:)`: Publish prepares before its upload and saves after it. Opaque outside the service; `isSpent` tells a retry
/// whether its bundle can still be sent. The service reads and replaces the state only inside its serializer
/// jobs, and the lock keeps `isSpent` safe to read from anywhere.
public final class PreparedCatalogUpdate: @unchecked Sendable {
    /// The account the update was prepared for; a commit for another account is refused.
    public let sub: String
    /// Kept for a re-run, which merges the same change onto a newer base.
    public let change: CatalogChange
    /// The audiences the stored catalog may have, held to again by each re-run; nil for any.
    public let requiredStoredAudience: Set<StoredCatalogAudience.Kind>?
    /// The audiences the update may be sealed for, held to again by each re-run; nil for any.
    public let requiredNewAudience: Set<CatalogAudience.Kind>?
    /// Asked before each signature of this update, a re-run's included.
    fileprivate let beforeSigning: SignatureCheck
    /// The catalog is emptied for an account that is deleted next (`CatalogTagService.removeAll(for:endsAccount:phase:)`).
    fileprivate let endsAccount: Bool
    private let lock = NSLock()
    private var current: PreparedCatalogState
    /// The first contentIDs a state of this update dropped, kept across re-runs: once the node holds the
    /// update, a re-run finds them gone and drops nothing.
    private var firstReplaced: [String]

    fileprivate init(sub: String, change: CatalogChange, requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                     requiredNewAudience: Set<CatalogAudience.Kind>?,
                     beforeSigning: @escaping SignatureCheck, endsAccount: Bool,
                     state: PreparedCatalogState) {
        self.sub = sub
        self.change = change
        self.requiredStoredAudience = requiredStoredAudience
        self.requiredNewAudience = requiredNewAudience
        self.beforeSigning = beforeSigning
        self.endsAccount = endsAccount
        self.current = state
        self.firstReplaced = state.listing?.replaced ?? []
    }

    /// The node refused the bundle's passkey or attestation: a commit must sign afresh.
    public var isSpent: Bool {
        lock.withLock {
            if case .spent = current { return true }
            return false
        }
    }

    /// Who the update's catalog is sealed for: everything in it, its profile and the recordings listed before included,
    /// not only what the change adds. A commit that merges again can seal it for another one, within
    /// `requiredNewAudience`. Nil when nothing is sealed, because the change leaves the catalog as it is or the update is
    /// spent.
    public var audience: CatalogAudience? {
        lock.withLock {
            guard case .signed(let update) = current else { return nil }
            return CatalogAudience(attribute: update.attribute)
        }
    }

    /// What the update resolved its publication to: nil for a removal, a rename and a spent update. Read it after the
    /// commit: a commit's re-run merges onto another base and resolves again. The contentID is the current resolution.
    /// `replaced` is what the current state drops and, with it, what the update first dropped that the resolved catalog
    /// no longer lists: when a `PUT` was saved and its answer lost, the next commit's re-run meets a catalog that
    /// already lists the entry, drops nothing, and still reports the replace it made. A contentID the resolved catalog
    /// lists is never reported as replaced.
    public var listing: CatalogListingResult? {
        lock.withLock {
            guard var listing = current.listing else { return nil }
            let catalog = current.catalog
            for contentID in firstReplaced where !contentID.utf8.elementsEqual(listing.contentID.utf8)
                && !listing.replaced.contains(where: { $0.utf8.elementsEqual(contentID.utf8) })
                && catalog?.entry(contentID: contentID) == nil {
                listing.replaced.append(contentID)
            }
            return listing
        }
    }

    /// The change left the catalog as it is because it already lists the publication's payload: nothing to sign or
    /// send, unless the catalog moves before the commit.
    public var isAlreadyListed: Bool {
        lock.withLock {
            if case .unchanged(_, .some) = current { return true }
            return false
        }
    }

    /// The contentIDs of the catalog the change was merged onto; nil for a spent update.
    var listedBefore: Set<String>? {
        lock.withLock {
            switch current {
            case .unchanged(let base, _): base.listed
            case .signed(let update): update.listedBefore
            case .spent: nil
            }
        }
    }

    fileprivate var state: PreparedCatalogState {
        get { lock.withLock { current } }
        set {
            lock.withLock {
                current = newValue
                if firstReplaced.isEmpty, let replaced = newValue.listing?.replaced { firstReplaced = replaced }
            }
        }
    }
}

/// Asked before a signature, with the session token. `isListed` says that the catalog lists the change's publication
/// already, and only who can open it changes.
typealias SignatureCheck = @Sendable (_ token: String, _ isListed: Bool) async throws -> Void

/// What a prepared update holds.
private enum PreparedCatalogState {
    /// The change leaves the base as it is; nothing was sealed or signed. A publication already listed still resolves
    /// to the entry that lists it.
    case unchanged(CatalogBase, CatalogListingResult?)
    /// A sealed envelope under a signed pointer, waiting for its `PUT /v2`.
    case signed(SignedCatalogUpdate)
    /// The node refused the bundle, so it can't be sent again.
    case spent

    /// What the state resolved its publication to; nil for a removal, a rename and a spent state.
    var listing: CatalogListingResult? {
        switch self {
        case .unchanged(_, let listing): listing
        case .signed(let update): update.listing
        case .spent: nil
        }
    }

    /// `SignedCatalogUpdate.audienceAttribute` of a signed state.
    var audienceAttribute: String? {
        if case .signed(let update) = self { return update.audienceAttribute }
        return nil
    }

    /// The catalog the state resolved to: the base's when unchanged, the signed one otherwise; nil for a spent state.
    var catalog: ArkavoCatalog.CreatorCatalog? {
        switch self {
        case .unchanged(let base, _): base.catalog
        case .signed(let update): update.catalog
        case .spent: nil
        }
    }
}

/// Where a merge started: the stored pointer's `seq` and `catalogHash`, or neither when there was no catalog
/// (404). The catalog has moved off it when a pointer read names anything else.
private struct CatalogBaseMark: Equatable {
    let seq: UInt64?
    let catalogHash: String?
}

/// The merge base: the opened catalog, the pointer that named it and the envelope's bytes, or an empty catalog with
/// neither when there is none.
private struct CatalogBase {
    let catalog: ArkavoCatalog.CreatorCatalog
    let pointer: CatalogPointer?
    let envelope: Data?

    var mark: CatalogBaseMark { CatalogBaseMark(seq: pointer?.seq, catalogHash: pointer?.catalogHash) }
    /// The contentIDs it lists.
    var listed: Set<String> { Set(catalog.entries.map(\.contentID)) }
}

/// A sealed envelope, the catalog it holds and the bundle that signs it, with the base it was merged from and the
/// attribute it is sealed under.
private struct SignedCatalogUpdate {
    let base: CatalogBaseMark
    /// The contentIDs of that base.
    let listedBefore: Set<String>
    let attribute: String
    /// The attribute of the audience a listing, or a first catalog, was prepared for; nil for a change that keeps the
    /// envelope's attribute. It is `attribute`, except while a listed catalog is being opened to everyone and its envelope
    /// keeps its earlier one.
    let audienceAttribute: String?
    let catalog: ArkavoCatalog.CreatorCatalog
    let envelope: Data
    let bundle: CatalogBundle
    let seq: UInt64
    /// What a publication was resolved to; nil for a removal and a rename.
    let listing: CatalogListingResult?
    /// `CatalogChange.remove` or `.removeAll`: it only takes content down, so it is sent under the attribute its
    /// envelope has.
    let isRemoval: Bool
}

/// Updates the creator's `arkavo.creator-catalog/2` catalog on the publishing node in two steps. The prepare checks the
/// token and the audience, reads `v2/catalogs/<sub>` with the bearer token past the URL cache, fetches the envelope its
/// pointer names, verifies and opens it, applies the change (building a listed recording's metadata from the version it
/// just read), re-seals the envelope, checks it with `CatalogPublicationCheck`, and signs a fresh pointer over it with
/// the account's passkey. The commit sends `PUT v2/catalogs/<sub>` naming its base (`If-Match`/`If-None-Match`); a
/// moved base, a 409 or a 412 runs the prepare once more. Each step is one `Serializer` job, and `upsert`/`remove` run
/// both in one. Publish prepares before its upload and commits after it, so a commit made as its own job first reads
/// the pointer again and saves only over the base it merged from.
///
/// A stored pointer is used only once `CatalogBundleVerifier` verifies its bundle for the account and it is no older than
/// one this device saved or read before (`CatalogSeqStore`). One this device has confirmed is known by its bytes, so
/// reading its own catalog again asks the identity service nothing. Emptying the catalog is held to neither rule, since
/// it keeps nothing of what is stored. But an update has to have a higher `seq` than the stored pointer, and above one that
/// can't be verified it goes no further than `CatalogSeqStore.reach(sub:)`.
///
/// A cancelled task ends each step with `CancellationError`, until the `PUT` is on its way: from then on nobody knows
/// whether it was saved, and the step ends with `CatalogTagError.outcomeUnknown`. Keep one service for a node: its jobs
/// run one at a time.
public final class CatalogTagService: Sendable {
    /// Serializes whole jobs run-to-completion. A plain actor is NOT enough:
    /// actor reentrancy releases isolation at every `await` inside a job
    /// (SE-0306), so two jobs would interleave their GET-merge-PUT cycles and
    /// drop entries. We chain each job behind the previous one's completion so
    /// cycles never overlap — caller N+1's body does not start until caller N's
    /// body has fully returned or thrown. On this device, concurrent publishes
    /// therefore serialize and no entry is lost. A cancelled caller cancels its own job, and one whose job hasn't
    /// started waits for no other.
    private actor Serializer {
        private var tail: Task<Void, Never> = Task {}

        func run<T: Sendable>(_ job: @escaping @Sendable () async throws -> T) async throws -> T {
            let previous = tail
            let task = Task {
                await Self.wait(for: previous)
                try Task.checkCancellation()
                return try await endingCancelled(job)
            }
            // Next caller chains behind this job, and behind the prior one, which a cancelled job doesn't wait for;
            // swallow the error in the chain link so one failure doesn't poison the queue, but still surface it
            // to this caller below.
            tail = Task {
                await previous.value
                _ = await task.result
            }
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        }

        /// Returns once the prior job has finished, or this one's task is cancelled.
        private static func wait(for previous: Task<Void, Never>) async {
            let first = FirstAnswer<Void>()
            Task {
                await previous.value
                first.give(())
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { first.install($0) }
            } onCancel: {
                first.give(())
            }
        }
    }

    private let baseURL: URL
    private let transport: PublishingTransport
    private let tokenProvider: @Sendable () async -> String?
    private let subProvider: @Sendable () async -> String?
    /// What the token says about the campaign of `sub`.
    private let campaignState: @Sendable (_ sub: String?) async -> PatreonCampaignState
    private let usesPurchaseAttribute: Bool
    private let everyoneProvider: @Sendable (_ sub: String) async throws -> Bool
    /// Whether a listing may close the catalog of `sub`, which is open to everyone on Arkavo.
    private let mayCloseCatalog: @Sendable (_ sub: String) async throws -> Bool
    /// Told the account whose catalog for everyone the node refused.
    private let everyoneRefused: @Sendable (_ sub: String) async -> Void
    /// Off, no listing is sealed under an official attribute. A removal keeps the attribute its envelope has whatever
    /// this is.
    private let everyoneAudience: Bool
    /// The creator picks free or paid for each recording of a catalog for everyone.
    private let paidInEveryoneCatalog: Bool
    private let blake3: @Sendable (Data) -> String
    private let signer: CatalogSigner
    private let identityKeys: any IdentityKeyLookup
    private let seqs: CatalogSeqStore
    private let sealer: any CatalogTDFSealing
    /// Where a catalog made before any recording is listed is sealed; every other one is sealed at its recording's KAS, or
    /// at the one its envelope has.
    private let kasURL: String
    private let manifests: any CatalogManifestStore
    private let scheme: ContentMarkingScheme
    /// The clock for the token check and the pointer's `issuedAt`.
    private let now: @Sendable () -> Date
    /// The device token for the passkey token a publish PUT is about to send; nil sends none.
    private let deviceToken: @Sendable (_ authToken: String) async -> String?
    private let log: PublishingLog
    private let serializer = Serializer()

    /// - Parameter baseURL: The publishing node.
    /// - Parameter tokenProvider: The stored session token, read at each use. It never leaves for another host than
    ///   `baseURL`, the identity service of `signer` and the KAS of `sealer`.
    /// - Parameter subProvider: The account that token names. The two are read one after the other: a token that names
    ///   another account, because someone signed in between them, counts as no sign-in.
    /// - Parameter campaignState: What the token says about the campaign of the account `sub`, read at each use; with
    ///   `subProvider` it decides the audience the envelope is sealed for. When it can't be told, the account's
    ///   audience is never its purchase attribute.
    /// - Parameter usesPurchaseAttribute: An account with no campaign seals a listing for its purchase attribute, not
    ///   its own.
    /// - Parameter everyoneProvider: Whether the creator chose everyone on Arkavo for the catalog of `sub`
    ///   (`CatalogAudienceChoice.isEveryone(sub:)`), read at each use: a listing is then sealed for the account's
    ///   official attribute, whatever campaign the token names. It throws when the choice can't be followed,
    ///   which refuses the listing. Read only while `everyoneAudience` is on, and never for a removal.
    /// - Parameter mayCloseCatalog: Whether a listing may close the catalog of `sub`, which is open to everyone, to the
    ///   account's own audience (`CatalogAudienceChoice.mayCloseCatalog(sub:)`). It throws when that can't be told.
    ///   Read only while `paidInEveryoneCatalog` is on, for a listing that would: false, the default, refuses it, and
    ///   so does what it throws.
    /// - Parameter everyoneRefused: Told the account whose catalog the node refused as `everyoneNotPermitted`
    ///   (`EveryoneAudiencePermission.forget(sub:)`), so its next listing asks the platform again.
    /// - Parameter everyoneAudience: Off, the default, no listing is sealed under an official attribute and
    ///   `everyoneProvider` is not asked. Taking content down never depends on it: it keeps the attribute the envelope
    ///   has.
    /// - Parameter paidInEveryoneCatalog: Off, the default, a catalog for everyone refuses a recording without the
    ///   official attribute. On, a catalog that lists recordings protected before is opened to everyone with none of
    ///   them taken down.
    /// - Parameter blake3: Lowercase hex BLAKE3 of the bytes, to verify a fetched envelope and name a sealed one.
    /// - Parameter identityKeys: The identity service's public keys, to verify a stored catalog this device hasn't
    ///   confirmed yet (`IdentityKeySet`).
    /// - Parameter sealer: Seals and opens the envelope and the entries' metadata at the KAS.
    /// - Parameter kasURL: The KAS of a catalog that starts with a profile, before it lists any recording: the one the app
    ///   protects recordings with (`TrustedKAS.platformURL`).
    /// - Parameter manifests: Where the check gets the recordings' `manifest.json`.
    /// - Parameter scheme: How the app marks a recording's content: a recording's audience is never read from a
    ///   marking.
    /// - Parameter deviceToken: The `X-Entity-Token` for the passkey token a `PUT` sends. It is given
    ///   that very token, answers nil for none, and never throws.
    public init(baseURL: URL, transport: PublishingTransport,
                tokenProvider: @escaping @Sendable () async -> String?,
                subProvider: @escaping @Sendable () async -> String?,
                campaignState: @escaping @Sendable (_ sub: String?) async -> PatreonCampaignState,
                usesPurchaseAttribute: Bool = false,
                everyoneProvider: @escaping @Sendable (_ sub: String) async throws -> Bool = { _ in false },
                mayCloseCatalog: @escaping @Sendable (_ sub: String) async throws -> Bool = { _ in false },
                everyoneRefused: @escaping @Sendable (_ sub: String) async -> Void = { _ in },
                everyoneAudience: Bool = false,
                paidInEveryoneCatalog: Bool = false,
                blake3: @escaping @Sendable (Data) -> String = { IrohBLAKE3.hex($0) },
                signer: CatalogSigner,
                identityKeys: any IdentityKeyLookup,
                seqs: CatalogSeqStore,
                sealer: any CatalogTDFSealing,
                kasURL: String,
                manifests: any CatalogManifestStore,
                scheme: ContentMarkingScheme,
                now: @escaping @Sendable () -> Date = { Date() },
                deviceToken: @escaping @Sendable (_ authToken: String) async -> String?,
                log: PublishingLog = .silent) {
        self.baseURL = baseURL
        self.transport = transport
        self.tokenProvider = tokenProvider
        self.subProvider = subProvider
        self.campaignState = campaignState
        self.usesPurchaseAttribute = usesPurchaseAttribute
        self.everyoneProvider = everyoneProvider
        self.mayCloseCatalog = mayCloseCatalog
        self.everyoneRefused = everyoneRefused
        self.everyoneAudience = everyoneAudience
        self.paidInEveryoneCatalog = paidInEveryoneCatalog
        self.blake3 = blake3
        self.signer = signer
        self.identityKeys = identityKeys
        self.seqs = seqs
        self.sealer = sealer
        self.kasURL = kasURL
        self.manifests = manifests
        self.scheme = scheme
        self.now = now
        self.deviceToken = deviceToken
        self.log = log
    }

    /// Lists a publication. Returns what it was resolved to.
    /// `prepare(_:for:requiredStoredAudience:requiredNewAudience:beforeSigning:phase:)` is the public way, which makes the
    /// caller say what happens before the signature.
    @discardableResult
    func upsert(_ publication: CatalogPublication,
                phase: @escaping PhaseHandler = { _ in }) async throws -> CatalogListingResult? {
        try await update(.list(publication), phase: phase).listing
    }

    /// Gives a contentID that the catalog of `account` lists another title, in one signed update. With another account signed
    /// in it is `.notAuthenticated`, before any request.
    /// - Returns: True when a catalog with the new title was signed and saved. False when nothing was changed: the catalog
    ///   doesn't list the contentID, since another device can have removed it, or lists it under `title` already. Nothing is
    ///   signed then, unless another device removed or renamed it while this update was being signed.
    @discardableResult
    public func rename(contentID: String, title: RecordingTitle, for account: String,
                       phase: @escaping PhaseHandler = { _ in }) async throws -> Bool {
        let update = try await update(.rename(contentID: contentID, title: title), expectedSub: account, phase: phase)
        if case .unchanged = update.state { return false }
        return true
    }

    /// Drops a contentID from the catalog of `account`. With another one signed in it is `.notAuthenticated`, before any
    /// request, here and in the methods below.
    public func remove(contentID: String, for account: String, phase: @escaping PhaseHandler = { _ in }) async throws {
        try await update(.remove(contentID: contentID), expectedSub: account, phase: phase)
    }

    /// Whether the node has a catalog of `account`: the pointer read, with no prompt. This is the node's answer alone, for
    /// an account about to be deleted: the catalog isn't verified, or compared with an earlier one.
    public func hasCatalog(for account: String) async throws -> Bool {
        let (token, sub) = try await session()
        guard sub == account else { throw CatalogTagError.notAuthenticated }
        guard CWTSubject.isUnexpired(token, now: Int64(now().timeIntervalSince1970)) else {
            log("Catalog: the session token has expired; nothing read")
            throw CatalogTagError.tokenExpired
        }
        return try await endingCancelled { try await self.fetchPointer(sub: sub, token: token) != nil }
    }

    /// Drops every entry of `account`'s catalog, and everything else it says, as one job. False when the catalog holds
    /// nothing: nothing is sealed, signed or sent.
    public func removeAll(for account: String, phase: @escaping PhaseHandler = { _ in }) async throws -> Bool {
        try await removeAll(for: account, endsAccount: false, phase: phase)
    }

    /// The same. For an account that is deleted next (`endsAccount`) this is its catalog's last update, which is held to no
    /// `CatalogSeqStore.reach(sub:)`. The creator's passkey still signs for it.
    func removeAll(for account: String, endsAccount: Bool, phase: @escaping PhaseHandler) async throws -> Bool {
        _ = try await session()
        return try await serializer.run {
            let prepared = try await self.performPrepare(.removeAll, expectedSub: account, endsAccount: endsAccount, phase: phase)
            if case .unchanged = prepared.state { return false }
            try await self.performCommit(prepared, phase: phase, ownJob: false)
            return true
        }
    }

    /// `IrohPublisher.acceptStoredCatalog(_:unverified:outdated:)`, which notes what this device listed as well.
    ///
    /// After `.outdated` the older catalog is the newest one this device goes by, and one saved after it is no refusal. For
    /// every other kind the creator's word is about that one answer: what this device knows of the newest catalog stays,
    /// and any other answer is held to it. A catalog that couldn't be verified is asked about again at each read
    /// (`LiveCatalog.isUnverified`), and is one like any other once it verifies.
    /// - Parameter note: Called with the contentIDs that the catalog lists, right before the acceptance is recorded, when what
    ///   this device listed can be missing there (`StoredCatalogRefusal.losesListings`). That catalog is opened for it, so one
    ///   that won't open isn't accepted. It can be called for an acceptance that isn't recorded then.
    func acceptStoredCatalog(_ refusal: StoredCatalogRefusal, unverified: Bool, outdated: Bool,
                             note: @escaping @Sendable (_ listed: Set<String>) -> Void = { _ in }) async throws {
        guard unverified == refusal.kind.isUnverified, outdated == refusal.kind.isOutdated else {
            throw CatalogTagError.storedCatalogRefused(refusal)
        }
        _ = try await session()
        try await serializer.run {
            let (token, sub) = try await self.session()
            guard sub.utf8.elementsEqual(refusal.sub.utf8) else {
                self.log("Catalog: another account is signed in; nothing accepted")
                throw CatalogTagError.notAuthenticated
            }
            guard CWTSubject.isUnexpired(token, now: Int64(self.now().timeIntervalSince1970)) else {
                throw CatalogTagError.tokenExpired
            }
            func changed() -> CatalogTagError {
                self.log("Catalog: what the node has isn't what was refused; nothing accepted")
                return .storedCatalogChanged
            }
            guard case .refused(let current, let pointer) = try await self.storedAnswer(sub: sub, token: token),
                  current == refusal else { throw changed() }
            if refusal.losesListings {
                note(try await self.openedBase(for: pointer, sub: sub, token: token).listed)
            }
            guard self.goOn(from: refusal, sub: sub) else { throw changed() }
            self.log("Catalog: going on from what the node has, as the creator said")
        }
    }

    /// Whether the account goes by an answer now (`CatalogSeqStore.goes(by:sub:)`).
    func goes(by answer: String, sub: String) -> Bool { seqs.goes(by: answer, sub: sub) }

    /// Records what a refusal that still holds lets the account go on from. False when this device knows more by now.
    private func goOn(from refusal: StoredCatalogRefusal, sub: String) -> Bool {
        guard let pointer = refusal.pointer else { return seqs.accept(.absence, over: refusal.known, sub: sub) }
        guard refusal.kind == .outdated else { return seqs.accept(.pointer(pointer), over: refusal.known, sub: sub) }
        // It verified just now. What it holds is known once it is opened.
        return seqs.goOn(from: ConfirmedCatalog(seq: pointer.seq, pointerDigest: pointer.digest, isEmpty: false),
                         over: refusal.known, sub: sub)
    }

    /// Reads, merges, seals, checks and signs a change without saving it, as one job.
    ///
    /// **A listing can widen who opens everything the catalog says.** It seals the whole document for the account's
    /// audience of now: the profile and every recording's entry listed before go along, though the creator wrote them when
    /// the catalog was for others. The two requirements are how a caller holds an update to what the creator was told.
    /// - Parameter account: The account the change is for: with another one signed in when the job runs it is
    ///   `.notAuthenticated`, before any request. Give the account the change was begun for, since someone else can sign in
    ///   while the job waits.
    /// - Parameter requiredStoredAudience: The audiences the stored catalog may have for the change to be made onto it;
    ///   any other is `.storedAudienceMismatch`, before anything is sealed or signed. The update keeps it, so a commit
    ///   that merges onto a newer catalog holds that one to it too: a catalog another device saved for other viewers
    ///   since the caller read `storedAudience()` is never sealed anew. Nil allows any.
    /// - Parameter requiredNewAudience: The audiences the update may be sealed for; any other is `.newAudienceMismatch`,
    ///   before anything is sealed or signed, and again at each merge of a commit. It is about what this change seals: one
    ///   that leaves the catalog as it is seals nothing, and `requiredStoredAudience` says who that may be for. Nil allows
    ///   any.
    /// - Parameter beforeSigning: Called with the session token once the change needs a signature, right before the
    ///   prompt. What it throws ends the prepare with nothing signed, and is thrown unchanged. The update keeps it, and a
    ///   commit that has to sign again asks it again first.
    public func prepare(_ change: CatalogChange, for account: String,
                        requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                        requiredNewAudience: Set<CatalogAudience.Kind>?,
                        beforeSigning: @escaping @Sendable (_ token: String) async throws -> Void,
                        phase: @escaping PhaseHandler = { _ in }) async throws -> PreparedCatalogUpdate {
        try await prepare(change, for: account, requiredStoredAudience: requiredStoredAudience,
                          requiredNewAudience: requiredNewAudience, check: { token, _ in try await beforeSigning(token) },
                          phase: phase)
    }

    /// The same, for a caller that has to know whether a signature is about an entry the catalog lists already.
    func prepare(_ change: CatalogChange, for account: String, requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                 requiredNewAudience: Set<CatalogAudience.Kind>?, check: @escaping SignatureCheck,
                 phase: @escaping PhaseHandler) async throws -> PreparedCatalogUpdate {
        _ = try await session()
        return try await serializer.run {
            try await self.performPrepare(change, expectedSub: account, requiredStoredAudience: requiredStoredAudience,
                                          requiredNewAudience: requiredNewAudience, beforeSigning: check, phase: phase)
        }
    }

    /// Saves a prepared update with the current token, as one job. Like every save, it goes only over
    /// the base its envelope was merged from; a moved base, a 409 or a 412 re-runs once. Whatever makes it sign again, the
    /// update's own `beforeSigning` is asked first, with the token of then; what that throws is thrown unchanged, with
    /// nothing signed, and the update stays as it was.
    public func commit(_ prepared: PreparedCatalogUpdate, phase: @escaping PhaseHandler = { _ in }) async throws {
        _ = try await session()
        try await serializer.run { try await self.performCommit(prepared, phase: phase, ownJob: true) }
    }

    /// A prepare and its commit in one job: nothing on this device can save between them, so the commit skips
    /// the token check the prepare just made. It still reads the pointer after the signature, before the PUT:
    /// another device can save while the prompt is open. The update is as the commit left it: unchanged when there was
    /// nothing to save in the end.
    @discardableResult
    private func update(_ change: CatalogChange, expectedSub: String? = nil,
                        phase: @escaping PhaseHandler) async throws -> PreparedCatalogUpdate {
        _ = try await session()
        return try await serializer.run {
            let prepared = try await self.performPrepare(change, expectedSub: expectedSub, phase: phase)
            try await self.performCommit(prepared, phase: phase, ownJob: false)
            return prepared
        }
    }

    /// The audience the signed-in account's catalog is sealed for: `CatalogAudience.resolve` of the account's campaign,
    /// the `sub`, `usesPurchaseAttribute` and the creator's choice of everyone on Arkavo. Throws `.noAudience` when
    /// there is none. The platform is asked only for a creator who made that choice, and without its permit this throws
    /// `.everyoneNotPermitted` or `.everyoneUnchecked`, never giving another audience in the choice's place. A listing
    /// is sealed for it; a removal never reads it (`signInAudience(sub:everyone:)`).
    public func audience() async throws -> CatalogAudience {
        try await audience(sub: await subProvider())
    }

    /// The audience of the account `sub`, as `audience()` reads it.
    func audience(sub: String?) async throws -> CatalogAudience {
        var everyone = false
        if everyoneAudience, let sub {
            do {
                everyone = try await everyoneProvider(sub)
            } catch EveryoneAudienceRefusal.notPermitted {
                log("Catalog: the account may not publish for everyone on Arkavo now; nothing listed")
                throw CatalogTagError.everyoneNotPermitted
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log("Catalog: whether the account may publish for everyone on Arkavo is unknown; nothing listed")
                throw CatalogTagError.everyoneUnchecked
            }
        }
        return try await signInAudience(sub: sub, everyone: everyone)
    }

    /// The audience what the token says gives the account `sub`, with `everyone` the choice of everyone on Arkavo.
    /// A removal whose envelope has no attribute to keep reads it without that choice: taking content down never asks
    /// the platform.
    private func signInAudience(sub: String?, everyone: Bool) async throws -> CatalogAudience {
        guard let audience = CatalogAudience.resolve(campaign: await campaignState(sub), subject: sub,
                                                     usesPurchaseAttribute: usesPurchaseAttribute,
                                                     everyone: everyone) else {
            throw CatalogTagError.noAudience
        }
        return audience
    }

    /// Who the stored catalog is sealed for, read with no prompt and nothing opened: the pointer, then the envelope it
    /// names, verified against it, and that envelope's own policy.
    public func storedAudience() async throws -> StoredCatalogAudience {
        let (token, sub) = try await session()
        guard CWTSubject.isUnexpired(token, now: Int64(now().timeIntervalSince1970)) else {
            throw CatalogTagError.tokenExpired
        }
        let envelope: Data? = try await endingCancelled {
            guard let pointer = try await self.readPointer(sub: sub, token: token) else { return nil }
            return try await self.fetchEnvelope(named: pointer)
        }
        return Self.audience(ofEnvelope: envelope, owner: sub)
    }

    /// Who an envelope of `owner`'s catalog is sealed for; `.noCatalog` without one.
    private static func audience(ofEnvelope envelope: Data?, owner: String) -> StoredCatalogAudience {
        guard let envelope else { return .noCatalog }
        guard let attribute = envelopeAttribute(of: envelope, owner: owner),
              let audience = CatalogAudience(attribute: attribute) else { return .unrecognized }
        return .sealed(audience)
    }

    /// The account's live catalog, read-only: the pointer read with the bearer token, then the
    /// envelope it names verified, opened and decoded, then every entry's metadata opened in one bulk rewrap and kept
    /// only when it is bound to its entry. A 404 is an empty catalog. It signs nothing, records no seq and runs outside
    /// the `Serializer`, so an open passkey prompt never holds it back.
    ///
    /// An envelope that won't open is `.catalogUnreadable` here, one that needs a newer app `.catalogNeedsNewerApp`,
    /// but a KAS that refuses the token (a 401 to either rewrap) is `.tokenExpired`: the account needs a sign-in. A KAS
    /// that can't be reached passes its error through. A denied or unreadable metadata TDF leaves its own entry without
    /// metadata. Any other failure of the whole bulk call gives no entry an outcome, so it is `.catalogUnreadable` too.
    ///
    /// Every entry carries its `CatalogItemInspector` conditions, judged by its metadata TDF's manifest and the
    /// manifest this device keeps for its payload. Inspection reads only those bytes: it sends no request and calls no
    /// KAS.
    ///
    /// What this device keeps of the account's publishes doesn't follow it: an app that publishes reads
    /// `IrohPublisher.liveCatalog(onPointer:)`, which sees to that.
    ///
    /// - Parameter onPointer: Called with the stored pointer's `catalogHash` as soon as it is read, before anything is
    ///   fetched or opened, so an app can show what it cached for that envelope. Not called for a 404.
    public func readLiveCatalog(onPointer: @escaping @Sendable (_ envelopeHash: String) async -> Void = { _ in })
        async throws -> LiveCatalog {
        try await endingCancelled { try await self.performLiveRead(onPointer: onPointer) }
    }

    private func performLiveRead(onPointer: @Sendable (_ envelopeHash: String) async -> Void) async throws -> LiveCatalog {
        let (token, sub) = try await session()
        guard CWTSubject.isUnexpired(token, now: Int64(now().timeIntervalSince1970)) else {
            throw CatalogTagError.tokenExpired
        }
        guard let (pointer, isUnverified) = try await readStored(sub: sub, token: token) else { return LiveCatalog(owner: sub) }
        await onPointer(pointer.catalogHash)
        let base = try await openedBase(for: pointer, sub: sub, token: token)
        let catalog = base.catalog
        let metadata = try await openMetadata(of: catalog.entries, token: token)
        var entries: [CatalogDisplayEntry] = []
        for (entry, metadata) in zip(catalog.entries, metadata) {
            let kept = await manifests.keptManifest(for: entry.payloadHash, size: entry.payloadSize)
            entries.append(CatalogDisplayEntry(entry: entry, metadata: metadata, conditions: CatalogItemInspector.conditions(
                of: entry, payloadManifest: kept?.json)))
        }
        return LiveCatalog(owner: catalog.owner, envelopeHash: pointer.catalogHash,
                           envelopeAttribute: Self.envelopeAttribute(of: base.envelope, owner: catalog.owner),
                           profile: catalog.profile, entries: entries, isUnverified: isUnverified)
    }

    /// The stored catalog a pointer names, for a read: one that won't open is `.catalogUnreadable`, and a token that the KAS
    /// refuses is `.tokenExpired`.
    private func openedBase(for pointer: CatalogPointer?, sub: String, token: String) async throws -> CatalogBase {
        do {
            return try await base(for: pointer, sub: sub, token: token, refusedToken: .tokenExpired)
        } catch CatalogTagError.catalogUnopenable {
            throw CatalogTagError.catalogUnreadable
        }
    }

    /// Every entry's metadata, opened in one bulk rewrap: a payload that decodes and is bound to its
    /// entry, else nil. A failure of the whole call fails the read: a refused token is `.tokenExpired`, a KAS that
    /// can't be reached and a cancellation pass through, and anything else is `.catalogUnreadable`, never a catalog
    /// of untitled entries.
    private func openMetadata(of entries: [ArkavoCatalog.CreatorCatalog.Entry],
                              token: String) async throws -> [CatalogEntryMetadata?] {
        guard !entries.isEmpty else { return [] }
        let opened: [Data?]
        do {
            opened = try await sealer.openAll(entries.map(\.metadata), token: token)
        } catch let error where isCancellation(error) || Self.isUnreachable(error) {
            throw error
        } catch BulkRewrapError.authenticationFailed {
            log("Catalog: the KAS refused the token for the entries' metadata")
            throw CatalogTagError.tokenExpired
        } catch {
            log("Catalog: the bulk rewrap of the entries' metadata failed as a whole")
            throw CatalogTagError.catalogUnreadable
        }
        guard opened.count == entries.count else {
            log("Catalog: the bulk open's answers can't be matched to the entries")
            throw CatalogTagError.catalogUnreadable
        }
        return zip(entries, opened).map { entry, plaintext in
            guard let plaintext, let metadata = try? CatalogEntryMetadata.decode(plaintext),
                  metadata.isBound(to: entry) else { return nil }
            return metadata
        }
    }

    /// The stored token and the account it is for, read now; `.notAuthenticated` when signed out. Every job reads it when
    /// it starts, and a caller reads it before it queues one, so nothing is queued when signed out.
    private func session() async throws -> (token: String, sub: String) {
        guard let token = await tokenProvider(), let sub = await subProvider() else {
            throw CatalogTagError.notAuthenticated
        }
        guard let holder = CWTSubject.sub(fromToken: token), holder.utf8.elementsEqual(sub.utf8) else {
            log("Catalog: the token names no account, or the token and the account are of different sign-ins")
            throw CatalogTagError.notAuthenticated
        }
        return (token, sub)
    }

    /// The token of now, after a wait that can outlast an earlier one: a passkey prompt. Another account's is
    /// `.notAuthenticated`.
    private func token(of account: String) async throws -> String {
        let (token, sub) = try await session()
        guard sub == account else {
            log("Catalog: another account signed in meanwhile; nothing sent")
            throw CatalogTagError.notAuthenticated
        }
        return token
    }

    /// The prepare: token → audience → read → open → change → metadata → seal → check → sign. Runs inside the
    /// `Serializer`.
    private func performPrepare(_ change: CatalogChange, expectedSub: String? = nil,
                                requiredStoredAudience: Set<StoredCatalogAudience.Kind>? = nil,
                                requiredNewAudience: Set<CatalogAudience.Kind>? = nil,
                                beforeSigning: @escaping SignatureCheck = { _, _ in }, endsAccount: Bool = false,
                                phase: PhaseHandler) async throws -> PreparedCatalogUpdate {
        let (token, sub) = try await session()
        if let expectedSub, sub != expectedSub {
            log("Catalog: another account is signed in; nothing prepared")
            throw CatalogTagError.notAuthenticated
        }
        // Before any request: the read and the KAS rewrap both carry the token.
        guard CWTSubject.isUnexpired(token, now: Int64(now().timeIntervalSince1970)) else {
            log("Catalog: the session token has expired; nothing read")
            throw CatalogTagError.tokenExpired
        }
        // A listing needs an audience before anything is read. A removal and a rename keep the current envelope's
        // attribute, so what is known of the account's audience never stops them here.
        if change.isListing { _ = try await audience(sub: sub) }
        try Task.checkCancellation()
        await phase(.readingCatalog)
        let base = try await currentBase(for: change, endsAccount: endsAccount, sub: sub, token: token)
        let state = try await sign(change, onto: base, requiredStoredAudience: requiredStoredAudience,
                                   requiredNewAudience: requiredNewAudience, beforeSigning: beforeSigning,
                                   endsAccount: endsAccount, phase: phase, sub: sub, token: token)
        return PreparedCatalogUpdate(sub: sub, change: change, requiredStoredAudience: requiredStoredAudience,
                                     requiredNewAudience: requiredNewAudience, beforeSigning: beforeSigning,
                                     endsAccount: endsAccount, state: state)
    }

    /// The commit. Runs inside the `Serializer`; `ownJob` when it is not the prepare's job.
    private func performCommit(_ prepared: PreparedCatalogUpdate, phase: PhaseHandler, ownJob: Bool) async throws {
        var (token, sub) = try await session()
        guard sub == prepared.sub else {
            log("Catalog: another account is signed in; the prepared update is kept")
            throw CatalogTagError.notAuthenticated
        }
        if ownJob {
            // None of these checks sends a request or spends the update, so a later commit can still send it.
            guard CWTSubject.isUnexpired(token, now: Int64(now().timeIntervalSince1970)) else {
                log("Catalog: the session token has expired; the prepared update is kept")
                throw CatalogTagError.tokenExpired
            }
        }
        // The prepare checked a listing's audience, but it can have gone since. Refuse before the base check's pointer
        // read, not only in the re-sign. It sends nothing and spends nothing either. A removal and a
        // rename have none to check: they keep the envelope's attribute.
        let audience: CatalogAudience? = prepared.change.isListing || prepared.state.audienceAttribute != nil
            ? try await audience(sub: sub) : nil
        try Task.checkCancellation()

        var state = prepared.state
        var rerunsLeft = 1
        // Seals and signs the change afresh over `base`, and keeps the result so a later commit can send it. Whoever
        // prepared it is asked as before the first signature: what is signed now can list what an earlier merge didn't.
        func signAgain(onto base: CatalogBase) async throws {
            state = try await sign(prepared.change, onto: base, requiredStoredAudience: prepared.requiredStoredAudience,
                                   requiredNewAudience: prepared.requiredNewAudience, beforeSigning: prepared.beforeSigning,
                                   endsAccount: prepared.endsAccount, phase: phase, sub: sub, token: token)
            prepared.state = state
            token = try await self.token(of: sub)
        }
        func readPointer() async throws -> CatalogPointer? {
            try await self.readPointer(for: prepared.change, endsAccount: prepared.endsAccount, sub: sub, token: token)
        }
        func currentBase() async throws -> CatalogBase {
            try await self.currentBase(for: prepared.change, endsAccount: prepared.endsAccount, sub: sub, token: token)
        }

        if case .spent = state {
            // The node refused this bundle: prepare afresh from a fresh read, as `upsert` does.
            log("Catalog: the prepared update was refused; preparing it again")
            try await signAgain(onto: currentBase())
        } else if case .signed(let update) = state, let audience,
                  update.attribute != audience.attribute, update.audienceAttribute != audience.attribute {
            // The account's audience changed since the listing was sealed (a Patreon campaign came or went, or the
            // creator turned everyone on Arkavo on or off): seal it afresh from a fresh read, so the check runs for
            // the audience of now. A listing prepared for this audience under the attribute its
            // envelope kept is as it should be.
            log("Catalog: the account's audience changed since the update was prepared; preparing it again")
            try await signAgain(onto: currentBase())
        } else if ownJob, case .unchanged(let base, _) = state {
            let stored = try await readPointer()
            if Self.hasMoved(from: base.mark, stored: stored) {
                log("Catalog: the catalog moved since the unchanged prepare; merging again")
                rerunsLeft = 0
                try await signAgain(onto: self.base(for: stored, sub: sub, token: token, refusedToken: .catalogUnopenable))
            }
        }

        while true {
            switch state {
            case .unchanged:
                return
            case .signed(let update):
                // After the signature, right before the PUT: save only over the base it was merged from.
                let stored = try await readPointer()
                if Self.hasMoved(from: update.base, stored: stored) {
                    guard rerunsLeft > 0 else {
                        log("Catalog: the catalog moved again during the prompt; giving up")
                        throw CatalogTagError.baseMoved
                    }
                    log("Catalog: the catalog moved before the update was saved; merging again")
                    rerunsLeft -= 1
                    try await signAgain(onto: base(for: stored, sub: sub, token: token, refusedToken: .catalogUnopenable))
                    continue
                }
                do {
                    try await sendCatalog(update, sub: sub, token: token, refused: { prepared.state = .spent })
                } catch CatalogTagError.httpFailure(let status, let message) where status == 409 || status == 412 {
                    // Another publish won, or saved after the read above. The first re-runs the cycle; a second
                    // ends it.
                    log("Catalog: another update was saved first")
                    guard rerunsLeft > 0 else {
                        throw status == 412 ? CatalogTagError.baseMoved : CatalogTagError.httpFailure(409, message)
                    }
                    rerunsLeft -= 1
                    try await signAgain(onto: currentBase())
                    continue
                }
                log("Catalog: the update is saved")
                if let pointer = try? CatalogPointer.decode(update.bundle.pointer) {
                    let isEmpty = update.catalog == ArkavoCatalog.CreatorCatalog(owner: sub)
                    seqs.confirm(ConfirmedCatalog(pointer, isEmpty: isEmpty), sub: sub)
                }
                return
            case .spent:
                // Not reachable: a spent update is prepared again above.
                throw CatalogTagError.signingFailed
            }
        }
    }

    // MARK: - The prepare

    /// The node's 403s that refuse the passkey itself; other 403s refuse the publish.
    private static let passkeyRefusals: Set<String> = [
        "passkey credential unknown",
        "passkey credential revoked",
        "passkey credential belongs to another subject",
    ]

    /// Applies the change to the base, then: the metadata of a listed recording, the sealed envelope, the check, and a
    /// pointer over the envelope signed with the passkey. `.unchanged` when the change leaves the base as it is, with
    /// nothing sealed, signed or prompted.
    ///
    /// A publication under a UUID-shaped contentID follows the Policy ID rules: the contentID is its own manifest's
    /// Policy ID, a payload the base lists under any contentID stays as it is, and its entry is version 1, never a
    /// higher one. Every publication drops the entries of `replacing` the base lists, in the same document. These
    /// refusals are a publication's alone: a removal is never refused by them, nor by the same rules as
    /// `CatalogPublicationCheck` applies them to the entries a removal keeps (`check`). A rename writes one entry's
    /// metadata again, and only that: the check and the gate hold it as they hold a publish.
    private func sign(_ change: CatalogChange, onto base: CatalogBase,
                      requiredStoredAudience: Set<StoredCatalogAudience.Kind>?,
                      requiredNewAudience: Set<CatalogAudience.Kind>?,
                      beforeSigning: SignatureCheck, endsAccount: Bool, phase: PhaseHandler,
                      sub: String, token: String) async throws -> PreparedCatalogState {
        let stored = Self.audience(ofEnvelope: base.envelope, owner: sub).kind
        if let requiredStoredAudience, !requiredStoredAudience.contains(stored) {
            log("Catalog: the stored catalog is for another audience than the caller allows; nothing sealed")
            throw CatalogTagError.storedAudienceMismatch(stored)
        }
        // Asked with the attribute an envelope or an entry's metadata is about to be sealed for, before either is.
        func holdToRequiredAudience(_ attribute: String) throws {
            guard let requiredNewAudience, let new = CatalogAudience(attribute: attribute)?.kind,
                  !requiredNewAudience.contains(new) else { return }
            log("Catalog: the update would be for another audience than the caller allows; nothing sealed")
            throw CatalogTagError.newAudienceMismatch(new)
        }
        // Only a listing resolves the account's audience up front; a removal asks for it only when the
        // envelope's own attribute can't be read, and a profile only when there is no envelope.
        var newAudience: CatalogAudience? = change.isListing ? try await audience(sub: sub) : nil
        // The document that was read, changed in place: that keeps its profile, `critical` and any key this version
        // doesn't know. A `CreatorCatalog` made from its entries would drop them.
        var catalog = base.catalog
        let publication: CatalogPublication?
        var listing: CatalogListingResult?
        let kasURL: String
        // A listing is sealed for the account's audience of now. A removal keeps the attribute the current envelope is
        // sealed under, as it keeps its KAS: hiding never changes who can open the catalog, and an entry can be hidden
        // while the others were protected for another audience than the token names now. That holds for each of the
        // attributes `CatalogEnvelope` accepts, whatever `usesPurchaseAttribute`, `everyoneAudience` and the creator's
        // choice of everyone on Arkavo are: taking content down never depends on them, and only a listing, which adds
        // to what viewers can open, is held to them. The one listing that keeps the envelope's attribute too is
        // `listingAttribute`'s, while a listed catalog is opened to everyone.
        let attribute: String
        switch change {
        case .list(let listed):
            guard let audience = newAudience else { throw CatalogTagError.noAudience }
            // Only a post-quantum archive is listed, even as the payload already listed.
            try requirePostQuantum(listed)
            // One whose policy can't be read is refused below.
            guard PolicyAttributes.isOfPackagedRecording(manifestJSON: listed.recordingManifest) != false else {
                log("Catalog: the archive isn't a packaged recording; nothing signed")
                throw CatalogTagError.recordingNotPackaged
            }
            let listsPolicyID = CatalogContentID.isUUIDShaped(listed.contentID)
            if listsPolicyID {
                // The node's rule, before anything is sealed: a UUID-shaped contentID is the Policy ID of the
                // recording's own manifest, lowercase.
                guard let policyID = CatalogContentID.policyUUID(ofManifestJSON: listed.recordingManifest),
                      policyID.utf8.elementsEqual(listed.contentID.utf8) else {
                    log("Catalog: the contentID is not the Policy ID of its recording's manifest; nothing signed")
                    throw CatalogTagError.notPolicyID(contentID: listed.contentID)
                }
            }
            let current = catalog.entry(contentID: listed.contentID)
            func listsSamePayload(_ entry: ArkavoCatalog.CreatorCatalog.Entry) -> Bool {
                entry.payloadHash.utf8.elementsEqual(listed.payloadHash.utf8)
            }
            // The same payload again leaves the entry, and its metadata, as they are. Under a Policy ID
            // that is the same TDF listed under any contentID: an entry under a file-name id keeps its id and its link,
            // and the update resolves to it. The same payload hash proves it is the same archive, so its
            // manifest is kept for later checks.
            if let same = current.flatMap({ listsSamePayload($0) ? $0 : nil })
                ?? (listsPolicyID ? catalog.entries.first(where: listsSamePayload) : nil) {
                await keepManifest(of: listed)
                let result = CatalogListingResult(contentID: same.contentID)
                guard isReadyToOpen(catalog, audience: audience, storedEnvelope: base.envelope, sub: sub) else {
                    return .unchanged(base, result)
                }
                // The entries stay as they are, and the envelope alone is sealed again, at the KAS it has.
                log("Catalog: every listed recording is for everyone or paid; the catalog opens to everyone")
                publication = listed
                listing = result
                kasURL = try self.kasURL(of: base.envelope)
                attribute = audience.attribute
                break
            }
            guard try await !closesOpenCatalog(base, audience: audience, sub: sub) else {
                log("Catalog: the catalog is open to everyone, which isn't chosen on this device; nothing is sealed")
                throw CatalogTagError.catalogOpenToEveryone
            }
            if listsPolicyID, current != nil {
                // A Policy ID names one TDF. Another payload under it is refused, never listed one version higher.
                log("Catalog: the contentID is listed with another payload; nothing signed")
                throw CatalogTagError.policyIDTaken(contentID: listed.contentID)
            }
            // The entries of the recording's earlier archive that the base lists: dropped in this same update.
            var replaced: [String] = []
            for candidate in listed.replacing where !candidate.utf8.elementsEqual(listed.contentID.utf8)
                && !replaced.contains(where: { $0.utf8.elementsEqual(candidate.utf8) })
                && catalog.entry(contentID: candidate) != nil {
                replaced.append(candidate)
            }
            // A replace is not growth: the limit counts the entries left.
            if current == nil, catalog.entries.count - replaced.count >= ArkavoCatalog.CreatorCatalog.maxEntries {
                throw CatalogTagError.catalogFull
            }
            let version: UInt64
            if listsPolicyID {
                version = 1
            } else if let next = catalog.version(forPublishing: listed.contentID, payloadHash: listed.payloadHash) {
                version = next
            } else {
                log("Catalog: no version left for the contentID")
                throw CatalogTagError.catalogUnreadable
            }
            let policy = try self.policy(of: listed)
            // A policy that names no audience attribute is refused here, before its metadata is sealed under it, with
            // the refusal the check gives a recording that lacks the catalog's attribute.
            guard policy.hasAudienceAttribute else {
                log("Catalog: the recording's policy names no audience attribute; nothing is sealed")
                throw lacksAttribute(audience.attribute, title: listed.title, listed: false)
            }
            // Refused before its metadata is sealed too, and whatever the envelope may keep: a device where the creator
            // chose everyone on Arkavo never lists one more recording that holds the catalog's opening back.
            guard !opensToEveryone(audience) || Self.carries(audience.attribute, in: policy.attributeFQNs) else {
                log("Catalog: the recording was protected before the catalog was open to everyone; nothing is sealed")
                throw lacksAttribute(audience.attribute, title: listed.title, listed: false)
            }
            // The entries that stay, and the listed one, whose metadata is sealed under its recording's policy.
            for contentID in replaced { _ = catalog.remove(contentID: contentID) }
            let kept = catalog.entries.filter { !$0.contentID.utf8.elementsEqual(listed.contentID.utf8) }
            attribute = listingAttribute(of: kept.map(Self.attributes(of:)) + [PolicyAttributes.read(body: policy.body) ?? []],
                                         audience: audience, storedEnvelope: base.envelope, sub: sub)
            try holdToRequiredAudience(attribute)
            let metadata = try await sealMetadata(of: listed, version: version, policy: policy)
            catalog.upsert(ArkavoCatalog.CreatorCatalog.Entry(
                contentID: listed.contentID, version: version, payloadHash: listed.payloadHash,
                payloadSize: listed.payloadSize, metadata: metadata))
            publication = listed
            listing = CatalogListingResult(contentID: listed.contentID, replaced: replaced)
            kasURL = policy.kasURL
        case .rename(let contentID, let title):
            // An entry removed meanwhile, from another device too, has no title to change.
            guard let entry = catalog.entry(contentID: contentID),
                  let renamed = try await renamedPublication(of: entry, to: title.text, token: token) else {
                return .unchanged(base, nil)
            }
            // The catalog stays as it is sealed, its KAS and its attribute, so a rename never changes who can open it,
            // whatever the audience of now is. An envelope whose attribute isn't one of the account's is left alone.
            kasURL = try self.kasURL(of: base.envelope)
            guard let kept = Self.envelopeAttribute(of: base.envelope, owner: sub) else {
                log("Catalog: the envelope isn't sealed under one attribute of its owner's; nothing renamed")
                throw CatalogTagError.unsealable
            }
            try holdToRequiredAudience(kept)
            try requirePostQuantum(renamed)
            let policy = try self.policy(of: renamed)
            guard policy.hasAudienceAttribute else {
                log("Catalog: the recording's policy names no audience attribute; nothing is sealed")
                throw lacksAttribute(kept, title: title.text, listed: true)
            }
            catalog.upsert(ArkavoCatalog.CreatorCatalog.Entry(
                contentID: entry.contentID, version: entry.version, payloadHash: entry.payloadHash,
                payloadSize: entry.payloadSize,
                metadata: try await sealMetadata(of: renamed, version: entry.version, policy: policy)))
            publication = renamed
            attribute = kept
        case .remove, .removeAll:
            if case .remove(let contentID) = change {
                guard catalog.remove(contentID: contentID) else { return .unchanged(base, nil) }
            } else {
                // The one change that starts afresh on purpose: the account is about to be deleted, so its profile and
                // whatever else the document says go with its entries.
                let empty = ArkavoCatalog.CreatorCatalog(owner: sub)
                guard catalog != empty else { return .unchanged(base, nil) }
                catalog = empty
            }
            publication = nil
            // The current envelope's KAS: hiding the last entry has no recording to take one from.
            kasURL = try self.kasURL(of: base.envelope)
            if let kept = Self.envelopeAttribute(of: base.envelope, owner: sub) {
                attribute = kept
            } else {
                attribute = try await signInAudience(sub: sub, everyone: false).attribute
            }
        case .setProfile(let profile, let basis):
            do {
                try catalog.setProfile(profile)
            } catch {
                log("Catalog: the profile can't be set; nothing signed")
                throw Self.refusal(toWrite: error)
            }
            // What this very update saved, when its answer was lost, is no other device's edit.
            guard catalog != base.catalog else { return .unchanged(base, nil) }
            guard base.catalog.profile == basis else {
                log("Catalog: the stored profile isn't the one that was edited; nothing signed")
                throw CatalogTagError.profileChanged
            }
            publication = nil
            if base.envelope == nil {
                // The first catalog, which lists nothing yet: sealed for the audience a listing would be, at the app's KAS.
                let audience = try await audience(sub: sub)
                newAudience = audience
                kasURL = self.kasURL
                attribute = audience.attribute
            } else {
                // Saying who the creator is never changes who can open the catalog.
                guard let kept = Self.envelopeAttribute(of: base.envelope, owner: sub) else {
                    log("Catalog: the envelope isn't sealed under one attribute of its owner's; nothing sealed")
                    throw CatalogTagError.unsealable
                }
                kasURL = try self.kasURL(of: base.envelope)
                attribute = kept
            }
        }
        // The last word on what a catalog may be sealed under, whatever chose it: a campaign's, or this account's own
        // value. A listing is held to `everyoneAudience` too, and so are a rename and a profile, so none is sealed under an
        // official attribute while it is off; a removal is not, so content can always be taken down.
        guard Self.permitsSeal(attribute, owner: sub, isRemoval: change.isRemoval,
                               everyoneAudience: everyoneAudience) else {
            log("Catalog: the catalog's attribute is not one this account may seal under; nothing sealed")
            throw CatalogTagError.unsealable
        }
        try holdToRequiredAudience(attribute)

        let document = try encode(catalog)
        let envelope = try await sealEnvelope(document, attribute: attribute, kasURL: kasURL)
        guard (1...CatalogEnvelope.maxBytes).contains(envelope.count) else { throw CatalogTagError.catalogTooLarge }
        let checked = try await check(catalog, envelope: envelope, attribute: attribute, publication: publication,
                                      isRemoval: change.isRemoval, listsNothingNew: !change.isListing, storedEnvelope: base.envelope, sub: sub, token: token)
        if let publication {
            // After the check, so a missing manifest is refused first, and over the manifests it checked.
            try await gate(publication, replacing: listing?.replaced ?? [], onto: base.catalog, checked: checked)
            // A rename's was kept already, or is with where it came from.
            if change.isListing { await keepManifest(of: publication) }
        }
        try Self.checkRequestSize(envelope: envelope, catalog: catalog)

        // A stored one is within reach once it was read; it is asked again here, where its seq is used.
        if let stored = base.pointer, !canFollow(stored, endsAccount: endsAccount, sub: sub) { throw outOfReach() }
        // The confirmed one counts too: it is above both when an older catalog is emptied, or none is left.
        guard let seq = CatalogPointer.nextSeq(stored: base.pointer?.seq, localHighest: seqs.newestSeq(sub: sub)),
              let indexHash = try? catalog.canonicalIndexHash(),
              let pointer = try? CatalogPointer(owner: sub, seq: seq, catalogHash: blake3(envelope),
                                                catalogSize: envelope.count, indexHash: indexHash,
                                                issuedAt: now()) else {
            log("Catalog: no valid pointer can follow the stored one")
            throw CatalogTagError.catalogUnreadable
        }

        try Task.checkCancellation()
        try await beforeSigning(token, publication.map { publication in
            base.catalog.entries.contains { $0.payloadHash.utf8.elementsEqual(publication.payloadHash.utf8) }
        } ?? false)
        try Task.checkCancellation()
        log("Catalog: signing")
        await phase(.signing)
        let seqs = self.seqs
        // A signed pointer exists once the assertion returns, so its seq is used from then on.
        let bundle = try await signer.sign(pointer: pointer.bytes, sub: sub, token: { try await self.token(of: sub) }) {
            seqs.record(sub: sub, seq: seq)
        }
        await phase(.saving)
        return .signed(SignedCatalogUpdate(base: base.mark, listedBefore: base.listed, attribute: attribute,
                                           audienceAttribute: newAudience?.attribute, catalog: catalog,
                                           envelope: envelope, bundle: bundle, seq: seq, listing: listing,
                                           isRemoval: change.isRemoval))
    }

    /// What a rename lists `entry` as: everything it says now, the publish date included, under `title`, with its
    /// recording's manifest, found as `check` finds it. Nil when that is its title already. An entry whose metadata doesn't
    /// open, isn't its own or can't be read whole is never replaced by a guess: that is `.entryUnopenable`. A KAS that refuses
    /// the token says nothing of the entry, so that is what it is for the envelope.
    private func renamedPublication(of entry: ArkavoCatalog.CreatorCatalog.Entry, to title: String,
                                    token: String) async throws -> CatalogPublication? {
        let current: CatalogEntryMetadata
        do {
            current = try CatalogEntryMetadata.decode(try await sealer.open(entry.metadata, token: token))
        } catch let error where isCancellation(error) || Self.isUnreachable(error) {
            throw error
        } catch KASRewrapError.authenticationFailed {
            log("Catalog: the KAS refused the token for the entry's metadata; nothing renamed")
            throw CatalogTagError.catalogUnopenable
        } catch {
            log("Catalog: the entry's metadata won't open; nothing renamed")
            throw CatalogTagError.entryUnopenable
        }
        guard current.isBound(to: entry) else {
            log("Catalog: the entry's metadata isn't bound to it; nothing renamed")
            throw CatalogTagError.entryUnopenable
        }
        guard !current.title.utf8.elementsEqual(title.utf8) else { return nil }
        let manifest: Data
        if let kept = await manifests.keptManifest(for: entry.payloadHash, size: entry.payloadSize) {
            manifest = kept.json
        } else if let found = try await manifests.manifests(for: [Self.manifestRequest(entry)])[entry.payloadHash] {
            manifest = found.json
            await keep(found, payloadHash: entry.payloadHash)
        } else {
            throw CatalogTagError.missingManifest(contentID: entry.contentID, title: current.title)
        }
        return CatalogPublication(contentID: entry.contentID, payloadHash: entry.payloadHash,
                                  payloadSize: entry.payloadSize, title: title, publishedAt: current.publishedAt,
                                  recordingManifest: manifest)
    }

    /// Refuses a publication whose archive isn't post-quantum: it is protected again first, and a manifest whose key access
    /// can't be read gives no policy.
    private func requirePostQuantum(_ publication: CatalogPublication) throws {
        switch TDFKeyWrap.of(manifestJSON: publication.recordingManifest) {
        case .postQuantum:
            break
        case .obsolete:
            log("Catalog: the archive isn't post-quantum; nothing signed")
            throw CatalogTagError.obsoleteArchive
        case .unreadable:
            log("Catalog: the archive has no readable key access; nothing signed")
            throw CatalogTagError.unsealable
        }
    }

    /// The policy the publication's metadata is sealed under, from its recording's manifest.
    private func policy(of publication: CatalogPublication) throws -> RecordingPolicy {
        do {
            return try RecordingPolicy(manifestJSON: publication.recordingManifest, scheme: scheme)
        } catch {
            log("Catalog: the recording's manifest gives no policy")
            throw CatalogTagError.unsealable
        }
    }

    /// The publication's metadata TDF at `version`.
    private func sealMetadata(of publication: CatalogPublication, version: UInt64, policy: RecordingPolicy) async throws -> Data {
        do {
            return try await CatalogMetadataBuilder.seal(publication, version: version, policy: policy, sealer: sealer)
        } catch {
            throw sealFailure(error)
        }
    }

    // MARK: - Opening a listed catalog to everyone

    /// Whether a listing for `audience` may open a listed catalog to everyone step by step: the creator picks free or
    /// paid for each recording, and chose everyone on Arkavo.
    private func opensToEveryone(_ audience: CatalogAudience) -> Bool {
        if case .everyone = audience { return paidInEveryoneCatalog }
        return false
    }

    /// The attribute the envelope of a listing's document is sealed under, whose entries carry `entries`: the audience's.
    ///
    /// While a listed catalog is opened to everyone, that waits for the last recording protected before: as long as one
    /// lacks the official attribute and every one carries the attribute the stored envelope is sealed under, the
    /// envelope keeps that attribute, so nothing is taken down and the same viewers open the catalog as before. A paid
    /// recording carries both. When neither attribute is on every recording it is the audience's all the same, and
    /// `check` refuses the listing by the name of one that lacks it.
    ///
    /// The kept attribute is the purchase or a campaign attribute, never the creator's own, which no recording carries
    /// beside the official one, and the purchase attribute only while `usesPurchaseAttribute` is on. An entry's
    /// attributes are read from the policy its metadata is sealed under, which `check` holds to its recording's
    /// manifest.
    private func listingAttribute(of entries: @autoclosure () -> [[String]], audience: CatalogAudience,
                                  storedEnvelope: Data?, sub: String) -> String {
        guard opensToEveryone(audience), let stored = keepableAttribute(of: storedEnvelope, sub: sub),
              case let entries = entries(),
              !entries.allSatisfy({ Self.carries(audience.attribute, in: $0) }),
              entries.allSatisfy({ Self.carries(stored, in: $0) }) else { return audience.attribute }
        log("Catalog: a listed recording was protected before the catalog was open to everyone; the envelope keeps its attribute")
        return stored
    }

    /// The attribute a stored envelope may keep while its catalog is opened to everyone; nil for one that is open
    /// already, and for one no paid recording can be listed in.
    private func keepableAttribute(of storedEnvelope: Data?, sub: String) -> String? {
        guard let stored = Self.envelopeAttribute(of: storedEnvelope, owner: sub),
              !CatalogAudience.isOfficialAttribute(stored), !CatalogAudience.isCreatorAttribute(stored),
              usesPurchaseAttribute || !CatalogAudience.isPurchaseAttribute(stored) else { return nil }
        return stored
    }

    /// Whether nothing listed holds the opening of `catalog` back any longer, though its envelope still has an earlier
    /// attribute: the last recording that did was removed, and a removal keeps the attribute. The next listing
    /// then seals it for everyone, one of a payload it already lists included.
    private func isReadyToOpen(_ catalog: ArkavoCatalog.CreatorCatalog, audience: CatalogAudience,
                               storedEnvelope: Data?, sub: String) -> Bool {
        opensToEveryone(audience) && keepableAttribute(of: storedEnvelope, sub: sub) != nil
            && catalog.entries.allSatisfy { Self.carries(audience.attribute, in: Self.attributes(of: $0)) }
    }

    /// Whether a listing for `audience` would close a catalog that lists recordings and is open to everyone, though it
    /// may stay open and the creator hasn't said on this device that it shouldn't: another device opened it. An emptied
    /// catalog closes to no one's recordings, and takes the audience of the next listing. Throws
    /// `.everyoneUnchecked` when the platform gave no answer on whether it may stay open.
    private func closesOpenCatalog(_ base: CatalogBase, audience: CatalogAudience, sub: String) async throws -> Bool {
        guard everyoneAudience, paidInEveryoneCatalog, !opensToEveryone(audience), !base.catalog.entries.isEmpty,
              let stored = Self.envelopeAttribute(of: base.envelope, owner: sub),
              CatalogAudience.isOfficialAttribute(stored) else { return false }
        do {
            return try await !mayCloseCatalog(sub)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log("Catalog: whether the open catalog may stay open is unknown; nothing listed")
            throw CatalogTagError.everyoneUnchecked
        }
    }

    /// Whether a listed recording that holds the opening back joins it when it is protected again as paid, with nothing
    /// removed: the envelope can keep its attribute, and that is the one the account's paid recordings carry now, or
    /// can once it is known whether the account has a campaign.
    private func paidJoinsOpening(storedEnvelope: Data?, sub: String) async -> Bool {
        guard let stored = keepableAttribute(of: storedEnvelope, sub: sub),
              let paid = try? await signInAudience(sub: sub, everyone: false) else { return false }
        return paid.attribute.utf8.elementsEqual(stored.utf8)
            || usesPurchaseAttribute && CatalogAudience.isCreatorAttribute(paid.attribute)
    }

    /// An entry whose metadata names no readable policy carries nothing.
    private static func attributes(of entry: ArkavoCatalog.CreatorCatalog.Entry) -> [String] {
        (try? CatalogTDF.manifestJSON(of: entry.metadata)).flatMap(PolicyAttributes.read(manifestJSON:)) ?? []
    }

    private static func carries(_ attribute: String, in attributes: [String]) -> Bool {
        attributes.contains { $0.utf8.elementsEqual(attribute.utf8) }
    }

    /// `CatalogPublishGate` over `base`, the catalog `publication` merges onto: each entry is judged by its metadata's
    /// manifest and its payload's manifest, as the live read judges it. The payload manifests are `checked`, the ones
    /// `check` resolved and checked by payload hash, kept or recovered, whether or not keeping them succeeded. An entry
    /// the publication replaces (its own contentID's, or one of `replacing`, which the update drops) has left the
    /// checked catalog: its payload is judged by the manifest this device keeps, and without one by its metadata alone.
    /// Throws `.obsoleteCryptoListed` while an entry is marked and `publication` updates none of them. A removal never
    /// comes here: it is never blocked, whichever entry it drops.
    private func gate(_ publication: CatalogPublication, replacing: [String],
                      onto base: ArkavoCatalog.CreatorCatalog, checked: [String: Data]) async throws {
        let dropped = Set(replacing)
        var marked: Set<String> = []
        for entry in base.entries {
            let replaced = entry.contentID.utf8.elementsEqual(publication.contentID.utf8)
                || dropped.contains(entry.contentID)
            var payloadManifest = checked[entry.payloadHash]
            if payloadManifest == nil, replaced {
                payloadManifest = await manifests.keptManifest(for: entry.payloadHash, size: entry.payloadSize)?.json
            }
            if !CatalogItemInspector.conditions(of: entry, payloadManifest: payloadManifest).isEmpty {
                marked.insert(entry.contentID)
            }
        }
        let change = CatalogPublishGate.Change.publish(contentID: publication.contentID, replacing: dropped,
                                                       archiveIsPostQuantum: true)
        if case .blocked(let count) = CatalogPublishGate.decide(change, marked: marked) {
            log("Catalog: a listed entry has obsolete crypto; nothing signed")
            throw CatalogTagError.obsoleteCryptoListed(count: count)
        }
    }

    /// The envelope: `document` sealed under `attribute` alone, no dissemination list, at `kasURL`, with
    /// `CatalogEnvelope.mimeType` and a fresh policy uuid.
    private func sealEnvelope(_ document: Data, attribute: String, kasURL: String) async throws -> Data {
        // Only an account's audience (`CatalogAudience.attribute`) or an attribute
        // `CatalogEnvelope.isEnvelopeAttribute` accepts comes here: a campaign's, or the owner's creator, purchase or
        // official attribute. Each is a fixed URL prefix and ASCII digits or a lowercase UUID, so it needs no JSON
        // escaping.
        let body = Data(#"{"dataAttributes":[{"attribute":"\#(attribute)"}],"dissem":[]}"#.utf8)
        do {
            return try await sealer.seal(document, policy: CatalogTDFPolicy(body: body, kasURL: kasURL),
                                         mimeType: CatalogEnvelope.mimeType)
        } catch {
            throw sealFailure(error)
        }
    }

    /// The one KAS the stored envelope names.
    private func kasURL(of envelope: Data?) throws -> String {
        guard let envelope, let urls = CatalogTDFManifest(ztdf: envelope)?.kasURLs, urls.count == 1,
              let url = urls.first else {
            log("Catalog: the current envelope doesn't name one KAS")
            throw CatalogTagError.unsealable
        }
        return url
    }

    /// `CatalogPublicationCheck` over the sealed envelope's manifest, every entry's nested metadata and every entry's
    /// recording manifest: the publication's from its archive, the others' from what this
    /// device keeps or, without one, from any source of `CatalogManifestStore`. A missing recording manifest or a
    /// recording without the envelope's `attribute` is refused naming the recording. Returns the recording
    /// manifests it checked, by payload hash, so `gate` judges exactly those bytes.
    ///
    /// The check's Policy ID rules cover every entry. One that breaks them and is not the publication's own refuses a
    /// publish and a rename, naming that entry's recording (`listedEntryRefused`), since the node would refuse the catalog. It never
    /// refuses a removal, so a recording can always be taken down: the entry is kept as it was listed, and the node
    /// decides.
    /// - Parameter listsNothingNew: Every recording the check refuses is in the catalog already.
    private func check(_ catalog: ArkavoCatalog.CreatorCatalog, envelope: Data, attribute: String,
                       publication: CatalogPublication?, isRemoval: Bool, listsNothingNew: Bool, storedEnvelope: Data?,
                       sub: String, token: String) async throws -> [String: Data] {
        var recordings: [String: Data] = [:]
        var unkept: [CatalogManifestRequest] = []
        for entry in catalog.entries where recordings[entry.payloadHash] == nil {
            if let publication, entry.payloadHash.utf8.elementsEqual(publication.payloadHash.utf8) {
                recordings[entry.payloadHash] = publication.recordingManifest
            } else if let kept = await manifests.keptManifest(for: entry.payloadHash, size: entry.payloadSize) {
                recordings[entry.payloadHash] = kept.json
            } else {
                unkept.append(Self.manifestRequest(entry))
            }
        }
        // One look for every entry this device keeps no manifest of, and none when it keeps them all.
        if !unkept.isEmpty {
            let found = try await manifests.manifests(for: unkept)
            for payloadHash in Set(unkept.map(\.payloadHash)) {
                guard let recovered = found[payloadHash] else { continue }
                recordings[payloadHash] = recovered.json
                await keep(recovered, payloadHash: payloadHash)
            }
        }
        guard let envelopeManifest = try? CatalogTDF.manifestJSON(of: envelope) else {
            throw CatalogTagError.unverifiable(.unreadableEnvelope)
        }
        // What is left to check: the catalog, less the kept entries a removal lets through. The check's indexes are
        // this copy's.
        var catalog = catalog
        var refusal: CatalogPublicationError
        while true {
            do throws(CatalogPublicationError) {
                try CatalogPublicationCheck.check(catalog, envelope: envelopeManifest, recordings: recordings)
                return recordings
            } catch {
                refusal = error
            }
            guard isRemoval else { break }
            switch refusal {
            case .recordingPolicyID(let index), .policyIDVersion(let index), .contentIDNotPolicyID(let index):
                let kept = catalog.entries[index].contentID
                log("Catalog: a kept entry has no usable Policy ID; the removal goes on")
                guard catalog.remove(contentID: kept) else { throw CatalogTagError.unverifiable(refusal) }
                continue
            default:
                break
            }
            break
        }
        log("Catalog: the check refused the catalog")
        switch refusal {
        case .recordingPolicyID(let index), .policyIDVersion(let index), .contentIDNotPolicyID(let index):
            let entry = catalog.entries[index]
            // No removal comes here. A publish's own entry passed the Policy ID rules before it was sealed, so this
            // is one without a Policy ID at all.
            if let publication, entry.contentID.utf8.elementsEqual(publication.contentID.utf8) {
                throw CatalogTagError.notPolicyID(contentID: entry.contentID)
            }
            throw CatalogTagError.listedEntryRefused(
                title: await localTitle(of: entry, recordingManifest: recordings[entry.payloadHash]))
        case .missingManifest(let index):
            let entry = catalog.entries[index]
            throw CatalogTagError.missingManifest(
                contentID: entry.contentID, title: await title(of: entry, publication: publication, token: token))
        case .lacksCatalogAttribute(let index):
            let entry = catalog.entries[index]
            // Every entry but the one a publish lists was already in the catalog; a removal and a rename list none.
            let listed = listsNothingNew || publication.map { !entry.contentID.utf8.elementsEqual($0.contentID.utf8) } ?? true
            let title = await title(of: entry, publication: publication, token: token)
            // By the envelope's attribute, never by `usesPurchaseAttribute`: a removal keeps the attribute its
            // envelope has, whichever the account would seal a listing for.
            var joinsAsPaid = false
            if listed, publication != nil, paidInEveryoneCatalog, CatalogAudience.isOfficialAttribute(attribute) {
                joinsAsPaid = await paidJoinsOpening(storedEnvelope: storedEnvelope, sub: sub)
            }
            throw lacksAttribute(attribute, title: title, listed: listed, joinsAsPaid: joinsAsPaid)
        default:
            throw CatalogTagError.unverifiable(refusal)
        }
    }

    /// The refusal of a recording whose policy lacks `attribute`, the one its catalog is sealed under: named by which
    /// kind of attribute that is, and for the official one also by whether the creator picks free or paid, with
    /// `joinsAsPaid` whether paid makes a listed one join the catalog's opening.
    private func lacksAttribute(_ attribute: String, title: String?, listed: Bool,
                                joinsAsPaid: Bool = false) -> CatalogTagError {
        if CatalogAudience.isCreatorAttribute(attribute) {
            return .recordingLacksCreatorAttribute(title: title, listed: listed)
        }
        if CatalogAudience.isPurchaseAttribute(attribute) {
            return .recordingLacksPurchaseAttribute(title: title, listed: listed)
        }
        if CatalogAudience.isOfficialAttribute(attribute) {
            return paidInEveryoneCatalog
                ? .recordingPredatesEveryoneCatalog(title: title, listed: listed, joinsAsPaid: joinsAsPaid)
                : .recordingLacksEveryoneAttribute(title: title, listed: listed)
        }
        return .recordingLacksCampaign(title: title, listed: listed)
    }

    /// The one attribute `envelope` is sealed under, when it is one accepted for the catalog of `owner`
    /// (`CatalogEnvelope.isEnvelopeAttribute`): a numeric campaign's, `owner`'s own, `owner`'s purchase attribute or
    /// `owner`'s official attribute. Nil for no envelope, one whose manifest or policy can't be read, and any other
    /// attribute list.
    ///
    /// It says what an existing envelope is sealed under, which a removal keeps, whatever a listing would be sealed for
    /// now (`CatalogAudience.resolve`).
    static func envelopeAttribute(of envelope: Data?, owner: String) -> String? {
        guard let envelope, let manifest = try? CatalogTDF.manifestJSON(of: envelope),
              let root = (try? JSONSerialization.jsonObject(with: manifest)) as? [String: Any],
              let information = root["encryptionInformation"] as? [String: Any],
              let encoded = information["policy"] as? String, let policyData = Data(base64Encoded: encoded),
              let policy = (try? JSONSerialization.jsonObject(with: policyData)) as? [String: Any],
              let body = policy["body"] as? [String: Any],
              let attributes = body["dataAttributes"] as? [Any], attributes.count == 1,
              let attribute = (attributes[0] as? [String: Any])?["attribute"] as? String,
              CatalogEnvelope.isEnvelopeAttribute(attribute, owner: owner) else { return nil }
        return attribute
    }

    /// The title a refusal names an entry by: the publication's, or the one in the entry's own metadata when it opens
    /// and is bound to the entry, else nil. It is never logged.
    private func title(of entry: ArkavoCatalog.CreatorCatalog.Entry, publication: CatalogPublication?,
                       token: String) async -> String? {
        if let publication, entry.contentID.utf8.elementsEqual(publication.contentID.utf8) { return publication.title }
        guard let plaintext = try? await sealer.open(entry.metadata, token: token),
              let metadata = try? CatalogEntryMetadata.decode(plaintext), metadata.isBound(to: entry) else {
            return nil
        }
        return metadata.title
    }

    /// The app's title of a listed entry's recording, or nil when this device doesn't have it. The recording's Policy
    /// ID is read from the manifest the check used.
    private func localTitle(of entry: ArkavoCatalog.CreatorCatalog.Entry, recordingManifest: Data?) async -> String? {
        await manifests.title(of: Self.manifestRequest(entry),
                              policyID: recordingManifest.flatMap(CatalogContentID.policyUUID(ofManifestJSON:)))
    }

    private static func manifestRequest(_ entry: ArkavoCatalog.CreatorCatalog.Entry) -> CatalogManifestRequest {
        CatalogManifestRequest(contentID: entry.contentID, payloadHash: entry.payloadHash, payloadSize: entry.payloadSize)
    }

    /// The manifest of an uploaded recording that is to be listed: the one this device keeps, else from any source of
    /// `CatalogManifestStore`. Throws `.missingManifest` when none has it.
    func recordingManifest(for payloadHash: String, size: UInt64) async throws -> Data {
        if let kept = await manifests.keptManifest(for: payloadHash, size: size) { return kept.json }
        return try await endingCancelled {
            guard let found = try await self.manifests.manifest(for: payloadHash, size: size) else {
                throw CatalogTagError.missingManifest(contentID: "", title: nil)
            }
            return found.json
        }
    }

    /// Keeps the publication's recording manifest, so a later removal or publish can check its entry.
    private func keepManifest(of publication: CatalogPublication) async {
        await keep(RecordingManifest(json: publication.recordingManifest, proof: .hashedArchive),
                   payloadHash: publication.payloadHash)
    }

    /// Keeps a recording manifest. A failure is logged and the cycle goes on: a later publish or another source gives
    /// it again.
    private func keep(_ manifest: RecordingManifest, payloadHash: String) async {
        do {
            try await manifests.store(manifest, for: payloadHash)
        } catch {
            log("Catalog: couldn't keep the recording's manifest")
        }
    }

    /// A seal's refusal: the recording's manifest or KAS can't give a policy or a usable key (`.unsealable`), the KAS's
    /// key answer included (`.kasPublicKey`). Anything else, a KAS that can't be reached included, passes through
    /// unchanged.
    private func sealFailure(_ error: any Error) -> any Error {
        switch error {
        case is CatalogRecordingPolicyError, is CatalogEntryMetadataError:
            log("Catalog: the metadata can't be built")
            return CatalogTagError.unsealable
        case is CatalogTDFError:
            log("Catalog: the seal was refused")
            return CatalogTagError.unsealable
        default:
            return error
        }
    }

    /// The document bytes. Refused here, before the seal, the passkey prompt and any upload, when they pass
    /// `CreatorCatalog.maxEncodedBytes`.
    private func encode(_ catalog: ArkavoCatalog.CreatorCatalog) throws(CatalogTagError) -> Data {
        do {
            return try catalog.encoded()
        } catch {
            log("Catalog: the document can't be written")
            throw Self.refusal(toWrite: error)
        }
    }

    /// Why a document can't be written, as the creator meets it. Removing a recording clears the two limits, and the
    /// profile's refusals are those of `setProfile`. Anything else is the generic failure of the catalog's checks, which
    /// nothing here leads to: each entry is built within the format's rules.
    static func refusal(toWrite error: CreatorCatalogError) -> CatalogTagError {
        switch error {
        case .tooManyEntries: .catalogFull
        case .tooLarge: .catalogTooLarge
        case .unsupportedProfile: .unsupportedProfile
        case .profile(let issue): .invalidProfile(issue)
        default: .unsealable
        }
    }

    /// Refuses, before a seq is used, a `PUT` body that would pass the node's limit: the bundle is at most
    /// `CatalogBundle.maxBytes`, so the envelope's base64url and the index decide.
    private static func checkRequestSize(envelope: Data, catalog: ArkavoCatalog.CreatorCatalog) throws(CatalogTagError) {
        let index: Data
        do {
            index = try catalog.encodedIndex()
        } catch {
            throw refusal(toWrite: error)
        }
        let document = (envelope.count * 4 + 2) / 3
        guard 64 + CatalogBundle.maxBytes + document + index.count <= CatalogPublishRequest.maxBytes else {
            throw CatalogTagError.catalogTooLarge
        }
    }

    // MARK: - Reads

    /// The pointer read and the envelope it names, opened. A KAS that refuses the token is an envelope that won't open
    /// here.
    private func currentBase(for change: CatalogChange, endsAccount: Bool, sub: String, token: String) async throws -> CatalogBase {
        try await base(for: readPointer(for: change, endsAccount: endsAccount, sub: sub, token: token), sub: sub, token: token,
                       refusedToken: .catalogUnopenable)
    }

    /// The stored pointer an update for `change` is merged onto. Emptying the catalog keeps nothing of it, so it takes
    /// what the node has: verified only when its seq is out of reach otherwise. Every other change takes
    /// `readPointer(sub:token:)`'s.
    private func readPointer(for change: CatalogChange, endsAccount: Bool, sub: String,
                             token: String) async throws -> CatalogPointer? {
        guard case .removeAll = change else { return try await readPointer(sub: sub, token: token) }
        guard let stored = try await fetchPointer(sub: sub, token: token) else { return nil }
        if canFollow(stored.pointer, endsAccount: endsAccount, sub: sub) { return stored.pointer }
        guard try await isVerified(stored.bundle, sub: sub) else { throw outOfReach() }
        seqs.confirm(ConfirmedCatalog(stored.pointer, isEmpty: false), sub: sub)
        return stored.pointer
    }

    /// Whether an update may follow a stored pointer that nothing shows to be the account's (`CatalogSeqStore.reach(sub:)`).
    /// Once the account ends, any may be followed that leaves a number.
    private func canFollow(_ pointer: CatalogPointer, endsAccount: Bool, sub: String) -> Bool {
        pointer.seq <= seqs.reach(sub: sub) || (endsAccount && pointer.seq < CatalogPointer.maxSeq)
    }

    /// The refusal of a catalog that isn't shown to be the account's, and whose seq no update here may follow. Its seq is
    /// above every known one, so it isn't older than a known one too.
    private func outOfReach() -> CatalogTagError {
        log("Catalog: the stored catalog can't be verified, and its seq is far above every known one")
        return .storedCatalogOutOfReach(.unverified)
    }

    private func readPointer(sub: String, token: String) async throws -> CatalogPointer? {
        try await readStored(sub: sub, token: token)?.pointer
    }

    /// The stored pointer, verified for the account and no older than the newest catalog this device knows of, or one the
    /// creator accepted, with whether that one still can't be verified; nil when there is no catalog, and none was known
    /// that held anything.
    private func readStored(sub: String, token: String) async throws -> (pointer: CatalogPointer, isUnverified: Bool)? {
        switch try await storedAnswer(sub: sub, token: token) {
        case .absent:
            // What is known stays: a node that has none now may have an older one later.
            return nil
        case .known(let pointer):
            return (pointer, false)
        case .unverified(let pointer):
            return (pointer, true)
        case .verifiedSince(let pointer, let known):
            seqs.goOn(from: ConfirmedCatalog(pointer, isEmpty: false), over: known, sub: sub)
            return (pointer, false)
        case .restored(let pointer, let known):
            seqs.accept(nil, over: known, sub: sub)
            return (pointer, false)
        case .newer(let pointer):
            seqs.confirm(ConfirmedCatalog(pointer, isEmpty: false), sub: sub)
            return (pointer, false)
        case .refused(let refusal, _):
            switch refusal.kind {
            case .unverified: log("Catalog: the stored catalog can't be verified")
            case .outdated: log("Catalog: the node has an older catalog than this device knows of")
            case .unverifiedAndOutdated: log("Catalog: the stored catalog can't be verified, and is older than a known one")
            case .missing: log("Catalog: the node has no catalog, where this device knows of one")
            }
            throw CatalogTagError.storedCatalogRefused(refusal)
        }
    }

    /// What the node has for an account, by what this device knows.
    private enum StoredAnswer {
        /// No catalog, and nothing is lost with it.
        case absent
        /// The very pointer this device saved, or verified when it read it.
        case known(CatalogPointer)
        /// The one the creator went on from though it couldn't be verified: it still can't, or nobody can tell now.
        case unverified(CatalogPointer)
        /// The same, and it verifies now.
        case verifiedSince(CatalogPointer, KnownCatalog)
        /// The newest known one again, where the creator had accepted another answer.
        case restored(CatalogPointer, KnownCatalog)
        /// Verified, and newer than any known.
        case newer(CatalogPointer)
        /// With the pointer that is refused, nil when there is none.
        case refused(StoredCatalogRefusal, CatalogPointer?)
    }

    /// Reads the stored pointer and judges it. It records nothing.
    private func storedAnswer(sub: String, token: String) async throws -> StoredAnswer {
        // Before the request: an update saved while it is out must not make its answer look old.
        let known = seqs.known(sub: sub)
        func refused(_ kind: StoredCatalogRefusal.Kind, _ pointer: CatalogPointer?) -> StoredAnswer {
            .refused(StoredCatalogRefusal(kind: kind, sub: sub, pointer: pointer.map { StoredPointerID($0) }, known: known,
                                          issuedAt: pointer?.issuedAt), pointer)
        }
        guard let stored = try await fetchPointer(sub: sub, token: token) else {
            return known.allowsAbsence ? .absent : refused(.missing, nil)
        }
        let pointer = stored.pointer
        let id = StoredPointerID(pointer)
        if known.newest?.pointerDigest == id.digest {
            return known.accepted == nil ? .known(pointer) : .restored(pointer, known)
        }
        if known.accepted == .pointer(id) {
            do {
                return try await isVerified(stored.bundle, sub: sub) ? .verifiedSince(pointer, known) : .unverified(pointer)
            } catch CatalogTagError.identityUnavailable {
                // The creator went on from it when it couldn't be verified either.
                return .unverified(pointer)
            }
        }
        // Both are asked, so the creator hears both.
        let isOutdated = known.floor.map { pointer.seq <= $0 } ?? false
        switch (try await isVerified(stored.bundle, sub: sub), isOutdated) {
        case (true, false): return .newer(pointer)
        case (true, true): return refused(.outdated, pointer)
        // Nothing to go on from: an update would have to be above its seq.
        case (false, _) where pointer.seq > seqs.reach(sub: sub): throw outOfReach()
        case (false, false): return refused(.unverified, pointer)
        case (false, true): return refused(.unverifiedAndOutdated, pointer)
        }
    }

    /// Whether a stored bundle verifies for the account. Without the identity service's keys nobody knows:
    /// `.identityUnavailable`, and a retry can succeed.
    private func isVerified(_ bundle: CatalogBundle, sub: String) async throws -> Bool {
        do {
            // No clock refuses it: an attestation dated after this device's clock says that the clock is wrong.
            _ = try await CatalogBundleVerifier.verify(bundle, subject: sub, keys: identityKeys, now: .max)
            return true
        } catch let error where isCancellation(error) {
            throw error
        } catch is CatalogBundleError {
            return false
        } catch {
            log("Catalog: no identity key set to verify the stored catalog with")
            throw CatalogTagError.identityUnavailable
        }
    }

    /// `GET /v2/catalogs/<sub>` with the bearer token, past the URL cache: the stored bundle and its pointer as the node
    /// has them, not verified, or nil when there is no catalog (404). A 403 `not entitled to catalog` is
    /// `.notEntitledToCatalog`.
    private func fetchPointer(sub: String, token: String) async throws -> (bundle: CatalogBundle, pointer: CatalogPointer)? {
        var request = request("v2/catalogs/\(sub)")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // A cached pointer would sign below the stored seq.
        Self.bypassCache(&request)
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request, within: .document(bytes: CatalogBundle.maxBytes))
        } catch is PublishingTransport.AnswerTooLarge {
            log("Catalog: the stored pointer is larger than one can be")
            throw CatalogTagError.catalogUnreadable
        }
        switch response.statusCode {
        case 200:
            guard let bundle = try? CatalogBundle.decode(data), let pointer = try? CatalogPointer.decode(bundle.pointer),
                  pointer.owner.utf8.elementsEqual(sub.utf8) else {
                log("Catalog: the stored pointer is unreadable")
                throw CatalogTagError.catalogUnreadable
            }
            return (bundle, pointer)
        case 404:
            return nil
        default:
            log("Catalog: the node refused the pointer read")
            let failure = Self.failure(response.statusCode, data)
            if failure == .httpFailure(403, "not entitled to catalog") { throw CatalogTagError.notEntitledToCatalog }
            throw failure
        }
    }

    /// The merge base for a stored pointer: the envelope it names, fetched by hash and verified, then
    /// opened through the KAS with the token and decoded for the `sub`. No pointer is an empty catalog. One that
    /// needs a newer app is `.catalogNeedsNewerApp`.
    /// - Parameter refusedToken: What a KAS that refuses the token (a 401) throws: the merge's `.catalogUnopenable`, or
    ///   the live read's `.tokenExpired`.
    private func base(for pointer: CatalogPointer?, sub: String, token: String,
                      refusedToken: CatalogTagError) async throws -> CatalogBase {
        guard let pointer else {
            // Nothing is stored, so there is nothing to keep.
            return CatalogBase(catalog: ArkavoCatalog.CreatorCatalog(owner: sub), pointer: nil, envelope: nil)
        }
        let envelope = try await fetchEnvelope(named: pointer)
        let plaintext: Data
        do {
            plaintext = try await sealer.open(envelope, token: token)
        } catch let error where isCancellation(error) || Self.isUnreachable(error) {
            // A KAS that can't be reached is no refusal: it reads as unreachable, and a Retry can succeed.
            throw error
        } catch KASRewrapError.authenticationFailed {
            log("Catalog: the KAS refused the token for the envelope")
            throw refusedToken
        } catch {
            log("Catalog: the envelope won't open")
            throw CatalogTagError.catalogUnopenable
        }
        do throws(CatalogDocumentError) {
            let catalog = try ArkavoCatalog.CreatorCatalog.decode(plaintext, owner: sub)
            if catalog == ArkavoCatalog.CreatorCatalog(owner: sub) { seqs.recordEmpty(pointer, sub: sub) }
            return CatalogBase(catalog: catalog, pointer: pointer, envelope: envelope)
        } catch .invalid(.unsupportedCritical) {
            log("Catalog: the catalog needs a newer app; it is left as it is")
            throw CatalogTagError.catalogNeedsNewerApp
        } catch {
            log("Catalog: the envelope is not this account's catalog")
            throw CatalogTagError.catalogUnopenable
        }
    }

    /// `GET /catalog-documents/<catalogHash>`, without the session token: the bytes are ciphertext, checked with
    /// `CatalogEnvelope.verify` against the pointer.
    private func fetchEnvelope(named pointer: CatalogPointer) async throws -> Data {
        let data: Data
        let response: HTTPURLResponse
        do {
            // `CatalogPointer.decode` holds its size to `CatalogEnvelope.maxBytes`.
            (data, response) = try await transport.send(request("catalog-documents/\(pointer.catalogHash)"),
                                                        within: .document(bytes: pointer.catalogSize))
        } catch let error where isCancellation(error) {
            throw error
        } catch {
            throw CatalogTagError.catalogUnreadable
        }
        guard response.statusCode == 200 else {
            log("Catalog: the node refused the envelope read")
            throw CatalogTagError.catalogUnreadable
        }
        do {
            try CatalogEnvelope.verify(data, pointer: pointer, blake3: blake3)
        } catch {
            log("Catalog: the envelope fails its pointer")
            throw CatalogTagError.catalogUnreadable
        }
        return data
    }

    /// Whether the catalog moved off `mark`: the stored pointer is another one, or there is one now where
    /// there was none, or none where there was one.
    private static func hasMoved(from mark: CatalogBaseMark, stored: CatalogPointer?) -> Bool {
        stored?.seq != mark.seq || stored?.catalogHash != mark.catalogHash
    }

    /// A transport failure (`URLError`), a 5xx answer to a rewrap (`KASRewrapError.httpError`,
    /// `BulkRewrapError.httpError`), or a bulk rewrap the KAS couldn't make its access check for
    /// (`BulkRewrapError.accessCheckUnavailable`). Anything else, of any type, is not.
    static func isUnreachable(_ error: any Error) -> Bool {
        if error is URLError { return true }
        if case .httpError(let status, _)? = error as? KASRewrapError { return status >= 500 }
        switch error as? BulkRewrapError {
        case .httpError(let status)?: return status >= 500
        case .accessCheckUnavailable?: return true
        default: return false
        }
    }

    // MARK: - The commit

    /// `PUT /v2/catalogs/<sub>` with `CatalogPublishRequest.body(envelope:bundle:catalog:blake3:)`, naming the base the
    /// envelope was merged from: `If-Match: "<seq>"` (the node's `ETag` for that pointer), or `If-None-Match: *` when
    /// there was no catalog. A node refusal of the passkey (403) or of its attestation (422) calls `refused`: the
    /// bundle can't be sent again, and the next publish signs afresh with an attestation of its own.
    private func sendCatalog(_ update: SignedCatalogUpdate, sub: String, token: String, refused: () -> Void) async throws {
        // A kept update is sent only under an attribute the account may seal it under now.
        guard Self.permitsSeal(update.attribute, owner: sub, isRemoval: update.isRemoval,
                               everyoneAudience: everyoneAudience) else {
            log("Catalog: the update's attribute is not one this account may publish under; nothing sent")
            throw CatalogTagError.unsealable
        }
        let body: Data
        do throws(CatalogPublishRequestError) {
            body = try CatalogPublishRequest.body(envelope: update.envelope, bundle: update.bundle, catalog: update.catalog,
                                                  blake3: blake3)
        } catch {
            log("Catalog: the publish request can't be built")
            switch error {
            case .index(let refusal): throw Self.refusal(toWrite: refusal)
            case .pointerMismatch: throw CatalogTagError.catalogUnreadable
            case .envelopeSize, .tooLarge: throw CatalogTagError.catalogTooLarge
            }
        }
        var request = request("v2/catalogs/\(sub)")
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setDeviceToken(await deviceToken(token))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let seq = update.base.seq {
            request.setValue("\"\(seq)\"", forHTTPHeaderField: "If-Match")
        } else {
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
        }
        request.httpBody = body
        try Task.checkCancellation()
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request, within: .save)
        } catch let error where Self.neverLeft(error) {
            throw error
        } catch {
            // The node may have the update: only its catalog says so now.
            log("Catalog: no answer to the update; whether it was saved is unknown")
            throw CatalogTagError.outcomeUnknown
        }
        guard (200...299).contains(response.statusCode) else {
            let failure = Self.failure(response.statusCode, data)
            log("Catalog: the node refused the update")
            guard case .httpFailure(let status, let message) = failure else { throw failure }
            // Only while the audience exists: a removal's refusal keeps the generic handling.
            if everyoneAudience, Self.refusesEveryone(status: status, message: message, attribute: update.attribute) {
                log("Catalog: the node refused a catalog sealed for everyone on Arkavo")
                await everyoneRefused(sub)
                throw CatalogTagError.everyoneNotPermitted
            }
            if status == 403, Self.passkeyRefusals.contains(message) {
                log("Catalog: the node refused the passkey")
                refused()
                throw CatalogTagError.passkeyRefused
            }
            if status == 422, Self.refusesAttestation(message) {
                // A 502 is no refusal: the bundle stays usable for a retry.
                log("Catalog: the node refused the attestation")
                refused()
            }
            throw failure
        }
    }

    /// Whether a catalog of `owner` may be sealed and sent under `attribute`: one `CatalogEnvelope.isEnvelopeAttribute`
    /// accepts for `owner`, and for a listing (`isRemoval` false) not an official attribute while `everyoneAudience` is
    /// off (`CatalogAudience.permitsEnvelopeAttribute`). A removal is never held to an audience flag.
    static func permitsSeal(_ attribute: String, owner: String, isRemoval: Bool, everyoneAudience: Bool) -> Bool {
        CatalogAudience.permitsEnvelopeAttribute(attribute, owner: owner, everyoneAudience: everyoneAudience || isRemoval)
    }

    /// Whether a node answer to the `PUT` of a catalog sealed under `attribute` says the account may not publish for
    /// everyone on Arkavo: the catalog is sealed for an official attribute, and the node answered 403
    /// `catalog attribute not permitted`, or the 422 `catalog policy must be one campaign or the creator attribute`.
    /// The same answers to a catalog sealed for anything else are not
    /// this refusal.
    static func refusesEveryone(status: Int, message: String, attribute: String) -> Bool {
        guard CatalogAudience.isOfficialAttribute(attribute) else { return false }
        switch (status, message) {
        case (403, "catalog attribute not permitted"),
             (422, "catalog policy must be one campaign or the creator attribute"): return true
        default: return false
        }
    }

    /// A node 422 that refuses the bundle's attestation itself: any `credential` reason, or a credential ID it doesn't
    /// name.
    private static func refusesAttestation(_ message: String) -> Bool {
        message.hasPrefix("invalid bundle: credential")
            || message == "invalid bundle: assertion credentialId does not match the attested credential"
    }

    // MARK: - Requests

    private func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "GET"
        return request
    }

    /// Sends `request` past the URL cache: neither the local cache nor an intermediary may answer it.
    private static func bypassCache(_ request: inout URLRequest) {
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
    }

    /// Whether a failed request certainly never reached the node: no connection was made.
    private static func neverLeft(_ error: any Error) -> Bool {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed,
             .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected, .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
             .badURL, .unsupportedURL: true
        default: false
        }
    }

    /// The server's `{"error": …}` message, or the body text. The node's two owner refusals of a catalog `PUT` keep the
    /// `contentIDs` their body names, and its 403 `publishing not permitted` keeps its `reason`: only a string is a
    /// reason, and no other refusal has one.
    static func failure(_ status: Int, _ body: Data) -> CatalogTagError {
        struct ErrorBody: Decodable {
            let error: String
            let contentIDs: [String]?
            let reason: String?

            enum CodingKeys: String, CodingKey { case error, contentIDs, reason }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                error = try container.decode(String.self, forKey: .error)
                contentIDs = try container.decodeIfPresent([String].self, forKey: .contentIDs)
                reason = try? container.decode(String.self, forKey: .reason)
            }
        }
        let decoded = try? JSONDecoder().decode(ErrorBody.self, from: body)
        let message = decoded?.error ?? String(data: body, encoding: .utf8) ?? ""
        switch (status, message) {
        case (403, "recording belongs to another account"):
            return .recordingOwnedByAnotherAccount(contentIDs: decoded?.contentIDs ?? [])
        case (422, "recording has no owner: push it again"):
            return .recordingHasNoOwner(contentIDs: decoded?.contentIDs ?? [])
        case (403, "publishing not permitted"):
            return .publishingNotPermitted(PublishDenyReason(code: decoded?.reason))
        default:
            return .httpFailure(status, message)
        }
    }
}

extension CatalogTagService {
    /// The service waits for it, so a main-actor closure can set what a view shows.
    public typealias PhaseHandler = @Sendable (CatalogUpdatePhase) async -> Void
}

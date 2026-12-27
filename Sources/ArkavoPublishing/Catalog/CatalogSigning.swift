import ArkavoCatalog
import CryptoKit
import Foundation

// What signing a catalog pointer needs on this device: the passkey sheet's answer, and the `seq` numbers it knows. The
// pointer, the bundle and base64url are ArkavoCatalog's `CatalogPointer`, `CatalogBundle` and `Base64URL`.

/// The passkey sheet's answer.
public struct CatalogAssertion: Sendable, Equatable {
    public let credentialID: Data
    public let authenticatorData: Data
    public let clientDataJSON: Data
    public let signature: Data
    public let userID: Data?

    public init(credentialID: Data, authenticatorData: Data, clientDataJSON: Data, signature: Data, userID: Data?) {
        self.credentialID = credentialID
        self.authenticatorData = authenticatorData
        self.clientDataJSON = clientDataJSON
        self.signature = signature
        self.userID = userID
    }
}

/// Shows the system passkey sheet over the app's own window and returns its answer.
/// `CatalogSigner.assertionRequest(relyingPartyID:challenge:allowedCredentialIDs:)` is the request to show. Throw the system's own
/// error unchanged: a cancelled sheet (`ASAuthorizationError.canceled`) is `CatalogTagError.signingCancelled`, any
/// other is `.signingFailed`.
public typealias CatalogAssertionProvider =
    @MainActor @Sendable (_ challenge: Data, _ allowedCredentialIDs: [Data]) async throws -> CatalogAssertion

// MARK: - What this device knows of a catalog's seq

/// The newest catalog of an account that this device knows the node had: one it saved, or one it read and verified.
struct ConfirmedCatalog: Hashable, Sendable {
    let seq: UInt64
    /// SHA-256 of the pointer's bytes.
    let pointerDigest: Data
    /// It says nothing: this device saved it so, or found it so when it opened it. A node that has none any more has lost
    /// nothing.
    let isEmpty: Bool

    init(seq: UInt64, pointerDigest: Data, isEmpty: Bool) {
        self.seq = seq
        self.pointerDigest = pointerDigest
        self.isEmpty = isEmpty
    }

    init(_ pointer: CatalogPointer, isEmpty: Bool) {
        self.init(seq: pointer.seq, pointerDigest: Self.digest(of: pointer), isEmpty: isEmpty)
    }

    static func digest(of pointer: CatalogPointer) -> Data { Data(SHA256.hash(data: pointer.bytes)) }
}

/// A stored pointer by its bytes.
struct StoredPointerID: Hashable, Sendable {
    let seq: UInt64
    /// SHA-256 of the bytes.
    let digest: Data

    init(seq: UInt64, digest: Data) {
        self.seq = seq
        self.digest = digest
    }

    init(_ pointer: CatalogPointer) {
        self.init(seq: pointer.seq, digest: ConfirmedCatalog.digest(of: pointer))
    }
}

/// What this device goes by when it reads an account's catalog.
struct KnownCatalog: Hashable, Sendable {
    /// What the creator said to go on from, though the rules refuse it: this one answer of the node and no other.
    enum Accepted: Hashable, Sendable {
        /// No catalog.
        case absence
        case pointer(StoredPointerID)
    }

    /// The newest confirmed catalog. Nothing the node answers makes this older; the creator does, who goes on from an
    /// older one that is shown to be theirs.
    var newest: ConfirmedCatalog?
    /// An answer beside the newest one: no catalog, or one that isn't shown to be the account's.
    var accepted: Accepted?

    init(newest: ConfirmedCatalog? = nil, accepted: Accepted? = nil) {
        self.newest = newest
        self.accepted = accepted
    }

    /// The seq any other catalog has to be above: the newest confirmed one's. What an accepted catalog says that isn't
    /// shown to be the account's never counts: the creator's own next catalog isn't held to it.
    var floor: UInt64? { newest?.seq }

    /// Whether a node without a catalog has lost nothing this device goes by, or the creator goes on without it.
    var allowsAbsence: Bool {
        switch accepted {
        case .absence: true
        case .pointer: false
        case nil: newest?.isEmpty ?? true
        }
    }

    fileprivate init(stored value: Any?) {
        guard let value = value as? [String: Any] else { return }
        if let seq = CatalogSeqStore.seq(value["seq"]), let digest = value["pointer"] as? Data,
           digest.count == SHA256.byteCount {
            newest = ConfirmedCatalog(seq: seq, pointerDigest: digest, isEmpty: value["empty"] as? Bool == true)
        }
        // No bytes: the creator accepted that there is none.
        switch value["accepted"] as? Data {
        case let digest? where digest.isEmpty: accepted = .absence
        case let digest? where digest.count == SHA256.byteCount:
            accepted = CatalogSeqStore.seq(value["acceptedSeq"]).map { .pointer(StoredPointerID(seq: $0, digest: digest)) }
        default: break
        }
    }

    /// Nil when nothing is known.
    fileprivate var stored: [String: Any]? {
        var value: [String: Any] = [:]
        if let newest {
            value = ["seq": NSNumber(value: newest.seq), "pointer": newest.pointerDigest, "empty": newest.isEmpty]
        }
        switch accepted {
        case .absence: value["accepted"] = Data()
        case .pointer(let pointer):
            value["accepted"] = pointer.digest
            value["acceptedSeq"] = NSNumber(value: pointer.seq)
        case nil: break
        }
        return value.isEmpty ? nil : value
    }
}

/// What a refusal of a stored catalog was about: the account, what the node had, and why that isn't used. Tell the
/// creator `kind`, and give the value to `IrohPublisher.acceptStoredCatalog(_:unverified:outdated:)` when they want to
/// go on from it.
public struct StoredCatalogRefusal: Hashable, Sendable {
    public enum Kind: Hashable, Sendable, CaseIterable {
        /// The stored catalog isn't shown to be signed by a passkey of this account, with a key the identity service
        /// lists now.
        case unverified
        /// The stored catalog is the account's, and older than one this device saved or read there. An update onto it
        /// drops what was listed since: nothing, when the newest one was emptied
        /// (`StoredCatalogRefusal.isNewestKnownEmpty`).
        case outdated
        /// Both: it isn't shown to be the account's, and it is older than one this device knows of.
        case unverifiedAndOutdated
        /// The node has no catalog, where this device saved or read one that wasn't emptied. An update would start
        /// another one with none of its recordings.
        case missing

        var isUnverified: Bool { self == .unverified || self == .unverifiedAndOutdated }
        var isOutdated: Bool { self == .outdated || self == .unverifiedAndOutdated }
    }

    public let kind: Kind
    /// When the refused catalog was signed, by the clock of the device that signed it: for `.outdated` alone, whose
    /// catalog is shown to be the account's. Nil for every other kind, since nobody vouches for what an unverified one
    /// says.
    public let issuedAt: Date?
    /// The newest catalog this device knows of listed nothing and said nothing: the creator emptied it, here or on another
    /// device. Going on from the older one that was refused loses nothing that was listed since, so don't tell the
    /// creator that it does.
    public var isNewestKnownEmpty: Bool { known.newest?.isEmpty ?? false }
    let sub: String
    /// The pointer the node had, nil when it had none.
    let pointer: StoredPointerID?
    /// What the node's answer was compared with.
    let known: KnownCatalog

    init(kind: Kind, sub: String, pointer: StoredPointerID?, known: KnownCatalog, issuedAt: Date? = nil) {
        self.kind = kind
        self.sub = sub
        self.pointer = pointer
        self.known = known
        self.issuedAt = kind == .outdated ? issuedAt : nil
    }
}

extension StoredCatalogRefusal {
    /// Whether going on from it can lose what this device listed. One that is no older lacks only what was removed from it.
    var losesListings: Bool { kind.isOutdated || kind == .missing }

    /// Which answer of the node it was, for a note that outlives the app's run.
    var answer: String { pointer.map { Self.answer($0.digest) } ?? Self.absence }

    fileprivate static let absence = "none"
    fileprivate static func answer(_ digest: Data) -> String { digest.map { String(format: "%02x", $0) }.joined() }
    /// The kind for a log line: never the account.
    public var description: String { "\(kind)" }
}

/// Two things this device keeps per account, each under its own storage key.
///
/// The highest signed `seq`, 1 to `CatalogPointer.maxSeq`, as `[sub: seq]`: only ever raised, and recorded once a
/// signature exists, whether or not its catalog was saved.
///
/// The newest confirmed catalog (`KnownCatalog`): recorded when the node has saved a catalog or one was read and
/// verified, never for a signature alone. A read is compared with it, so an update is never merged onto a catalog older
/// than one this device has seen. No answer of the node lowers it: one that has no catalog any more, or an older one, takes
/// nothing off it. The creator alone does, by going on from an older one that verifies; from then on that is the
/// newest. An answer that doesn't verify, or none, is kept beside it when the creator goes on from that.
///
/// An update is signed above both, and above the stored catalog's seq. While nothing shows that catalog to be the
/// account's, its seq counts no further than `unverifiedReach` above the two (`reach(sub:)`). The last update of an account
/// that is deleted next is held to no such bound.
///
/// Both are about one publishing node: use other keys for another node. Use one store for an account's reads and saves,
/// as each change is made under its lock.
public struct CatalogSeqStore: Sendable {
    let storage: any PublishingStorage
    let key: String
    let confirmedKey: String
    private let lock = NSLock()

    /// How far a catalog's seq may be above every one known here while nothing shows it to be the account's. Each save
    /// adds one to it, so an account's own catalog doesn't get there.
    static let unverifiedReach: UInt64 = 1 << 20

    public init(storage: any PublishingStorage, key: String, confirmedKey: String) {
        self.storage = storage
        self.key = key
        self.confirmedKey = confirmedKey
    }

    public func highest(sub: String) -> UInt64? {
        Self.seq(storage.dictionary(forKey: key)[sub])
    }

    public func record(sub: String, seq: UInt64) {
        lock.withLock { raise(sub: sub, to: seq) }
    }

    /// The highest seq an update is signed for here, or was, or that a confirmed catalog has; nil when none is known.
    func newestSeq(sub: String) -> UInt64? {
        [highest(sub: sub), known(sub: sub).newest?.seq].compactMap(\.self).max()
    }

    /// The highest seq a stored catalog that isn't shown to be the account's can have and still be followed by an update.
    func reach(sub: String) -> UInt64 {
        // `maxSeq` is far below what overflows.
        min((newestSeq(sub: sub) ?? 0) + Self.unverifiedReach, CatalogPointer.maxSeq)
    }

    /// Forgets the newest confirmed catalog of `sub`, and what the creator accepted instead of one: for an account that was
    /// deleted, or one whose state the app drops from this device. The next read starts from what the node has, so call it
    /// for these alone and never for an answer of the node. The highest signed `seq` stays.
    public func forgetConfirmed(sub: String) {
        lock.withLock { setKnown(KnownCatalog(), sub: sub) }
    }

    /// Whether the account goes by an answer (`StoredCatalogRefusal.answer`) now: the creator accepted it, or it is the newest
    /// confirmed catalog.
    func goes(by answer: String, sub: String) -> Bool {
        let known = known(sub: sub)
        if let newest = known.newest, StoredCatalogRefusal.answer(newest.pointerDigest) == answer { return true }
        return switch known.accepted {
        case .absence: answer == StoredCatalogRefusal.absence
        case .pointer(let pointer): answer == StoredCatalogRefusal.answer(pointer.digest)
        case nil: false
        }
    }

    func known(sub: String) -> KnownCatalog {
        KnownCatalog(stored: storage.dictionary(forKey: confirmedKey)[sub])
    }

    /// Records a catalog the node has, unless a newer one is recorded. What the creator accepted before is over with it.
    func confirm(_ catalog: ConfirmedCatalog, sub: String) {
        lock.withLock {
            if let newest = known(sub: sub).newest, newest.seq >= catalog.seq { return }
            setKnown(KnownCatalog(newest: catalog), sub: sub)
        }
    }

    /// Records the answer the creator said to go on from, beside the newest confirmed catalog, or nil when the node has
    /// that one again. False, with nothing recorded, when `known` is no longer what is kept.
    @discardableResult
    func accept(_ answer: KnownCatalog.Accepted?, over known: KnownCatalog, sub: String) -> Bool {
        lock.withLock {
            guard self.known(sub: sub) == known else { return false }
            setKnown(KnownCatalog(newest: known.newest, accepted: answer), sub: sub)
            return true
        }
    }

    /// Makes a verified catalog that the creator said to go on from the newest one, though a newer one was known. The next
    /// signature is above that one's seq all the same. False, with nothing recorded, when `known` is no longer what is
    /// kept.
    @discardableResult
    func goOn(from catalog: ConfirmedCatalog, over known: KnownCatalog, sub: String) -> Bool {
        lock.withLock {
            guard self.known(sub: sub) == known else { return false }
            if let newest = known.newest { raise(sub: sub, to: newest.seq) }
            setKnown(KnownCatalog(newest: catalog), sub: sub)
            return true
        }
    }

    /// Records that the newest confirmed catalog says nothing, once it was opened. Any other pointer changes nothing.
    func recordEmpty(_ pointer: CatalogPointer, sub: String) {
        lock.withLock {
            let known = known(sub: sub)
            guard let newest = known.newest, !newest.isEmpty,
                  newest.pointerDigest == ConfirmedCatalog.digest(of: pointer) else { return }
            setKnown(KnownCatalog(newest: ConfirmedCatalog(pointer, isEmpty: true), accepted: known.accepted), sub: sub)
        }
    }

    private func raise(sub: String, to seq: UInt64) {
        guard seq > (highest(sub: sub) ?? 0) else { return }
        var stored = storage.dictionary(forKey: key)
        stored[sub] = NSNumber(value: seq)
        storage.setObject(stored, forKey: key)
    }

    private func setKnown(_ catalog: KnownCatalog, sub: String) {
        var all = storage.dictionary(forKey: confirmedKey)
        let value = catalog.stored
        guard value != nil || all[sub] != nil else { return }
        all[sub] = value
        storage.setObject(all.isEmpty ? nil : all, forKey: confirmedKey)
    }

    fileprivate static func seq(_ value: Any?) -> UInt64? {
        guard let value = integer(value), (1...CatalogPointer.maxSeq).contains(value) else { return nil }
        return value
    }

    /// A non-negative integer `NSNumber`: neither a Boolean nor fractional nor negative.
    private static func integer(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        switch String(cString: number.objCType) {
        case "Q": return number.uint64Value
        case "c", "C", "s", "S", "i", "I", "l", "L", "q":
            let signed = number.int64Value
            return signed >= 0 ? UInt64(signed) : nil
        default: return nil
        }
    }
}

import AuthenticationServices
import Foundation

/// A registration whose passkey was made but whose account isn't known to exist yet (#109).
///
/// While a record lasts, identity's 404 `Unknown Passkey` for its passkey is final only from
/// `notBefore`: until then identity may still be creating the account, and reporting the passkey
/// would remove the only one the account has.
///
/// Every Arkavo app on the device shares one list of these in the keychain. ArkavoKit 0.32.0 reads
/// the first three fields and ignores the others, and drops them when it writes the list again, so
/// the others are best-effort: any of them can be nil.
struct UnconfirmedRegistration: Codable, Equatable, Sendable {
    let credentialID: Data
    /// From when identity's 404 for the passkey is final.
    var notBefore: Date
    /// identity said the account was created (500 `registered`): a 404 is final only a day after
    /// `notBefore` (`ArkavoClient.createdAccountGrace`).
    var created: Bool
    /// The name the registration asked for.
    var handle: String? = nil
    /// When the registration's `POST /register` was sent.
    var startedAt: Date? = nil
    /// The bundle identifier of the app that ran the registration. nil also for a record a sign-in
    /// made (503 `registration_pending`), which can't know.
    var app: String? = nil
}

/// A registration whose passkey was made but whose account isn't known to exist yet (#109): the one
/// `confirmRegistration()` checks. Read it with `ArkavoClient.pendingRegistration()`, which shows no
/// passkey sheet.
///
/// Gate account creation on time, not on whether one of these exists. For an attempt this app
/// started (`isThisApp == true`), keep Create Account disabled until `retryAfter`. After that, show
/// that the account is being confirmed, with Check Again (`confirmRegistration()`) and Start Over.
/// That way a deleted passkey, or another app's stale attempt, can never lock the form. ArkavoKit
/// keeps the record either way, since it still decides whether that passkey may be reported.
///
/// Start Over after an attempt whose account identity did create leaves that account behind. The
/// person reaches it only by signing in with that attempt's passkey; with that passkey gone, nobody
/// can sign in to it. Registering the same name again is refused (identity answers 409).
///
/// To confirm a particular attempt, pick it by `isThisApp`, `handle` and `startedAt`, and pass it to
/// `confirmRegistration(_:)`, or to `checkRegistration(_:)` to learn why when the check can't tell.
public struct PendingRegistration: Equatable, Sendable {
    /// Identifies the registration to `confirmRegistration(_:)`, and is for nothing else. Opaque: don't
    /// persist, log or show it.
    public let id: String
    /// From when `confirmRegistration()` can tell whether the account exists. Before then identity
    /// may still be creating it. Never before, and never more than `ArkavoClient.maxReportedRetryWait`
    /// (5 minutes) after, the moment it was read, even if the device's clock was ahead when the
    /// registration was recorded.
    public let retryAfter: Date
    /// From when identity's "no such account" for the passkey is final: `retryAfter`, or a day after
    /// it when `identityCreated`. Until then a sign-in that finds no account reports nothing.
    public let finalAfter: Date
    /// identity said the account was created (500 `registered`), though no sign-in has seen it yet.
    public let identityCreated: Bool
    /// The name the registration asked for. nil when not recorded.
    public let handle: String?
    /// When the registration was sent to identity. nil when not recorded.
    public let startedAt: Date?
    /// Whether this app started the registration. nil when that wasn't recorded: a record written
    /// or rewritten by ArkavoKit 0.32.0, or one a sign-in made. nil doesn't mean another app's.
    public let isThisApp: Bool?

    public init(id: String, retryAfter: Date, finalAfter: Date, identityCreated: Bool, handle: String?,
                startedAt: Date?, isThisApp: Bool?) {
        self.id = id
        self.retryAfter = retryAfter
        self.finalAfter = finalAfter
        self.identityCreated = identityCreated
        self.handle = handle
        self.startedAt = startedAt
        self.isThisApp = isThisApp
    }
}

/// `ArkavoClient.pendingRegistration()` couldn't read the device's registration records, for instance
/// while the device is locked. Not the same as no registration pending: ask again later.
public struct PendingRegistrationUnreadable: Error, Equatable, Sendable {
    public init() {}
}

/// What `ArkavoClient.checkRegistration(_:)` found out about a pending registration. One `switch`
/// covers every outcome.
public enum RegistrationCheck: Equatable, Sendable {
    /// The registration created its account. This is the `Registration` that `confirmRegistration(_:)`
    /// returns: the account, its `handle`, and whether a session opened (`hasSession`).
    case confirmed(Registration)
    /// identity says finally that the registration never created an account. ArkavoKit has already
    /// reported the passkey to the system and forgotten the registration. Don't report the passkey again.
    /// Registering again is safe.
    case noAccount
    /// It can't be known yet. The registration stays pending and its passkey is kept. Check again from
    /// `retryAfter`: never before now, and never more than `ArkavoClient.maxReportedRetryWait` after.
    case inconclusive(reason: InconclusiveReason, retryAfter: Date)

    /// Why a check couldn't tell. Compare it with the static values. More may be added, so a `switch`
    /// over it needs a `default`: treat a reason the app doesn't know as inconclusive, with its general
    /// caption. ArkavoKit has no wording for any of them; captions are the app's.
    public struct InconclusiveReason: Hashable, Sendable, CustomStringConvertible {
        public let description: String

        private init(_ description: String) {
            self.description = description
        }

        /// No answer came from identity: the connection failed or timed out, or the reply was lost.
        /// Only then. Anything identity answered is never `unreachable`.
        public static let unreachable = InconclusiveReason("unreachable")
        /// identity answered 503 `registration_pending`: the registration may still create the account.
        public static let pending = InconclusiveReason("pending")
        /// identity has no account for the passkey yet, but its "no such account" isn't final. Either the
        /// registration's time hasn't come (`PendingRegistration.finalAfter`, later when `identityCreated`)
        /// or the device's records couldn't be read to tell, for instance while it is locked. In that
        /// last case `retryAfter` is `ArkavoClient.unreadableRecordsWait` away, not now: checking again at
        /// once can't tell more.
        public static let notFinalYet = InconclusiveReason("notFinalYet")
        /// The device's passkey sheet failed rather than being closed, or answered with another passkey.
        /// Nothing was sent to identity for the registration's passkey.
        public static let passkeySheetFailed = InconclusiveReason("passkeySheetFailed")
        /// identity answered anything else, including a 5xx other than `registration_pending`. Also
        /// any other failure ArkavoKit can't classify.
        public static let identityError = InconclusiveReason("identityError")
    }
}

/// What identity's answer to a sign-in meant for a pending registration, noted where the answer is read
/// (`passkeyCeremony`), for `checkRegistration(_:)`.
@MainActor
final class RegistrationSignInAnswer {
    /// identity's 404 was final, and the passkey was reported to the system.
    var reportedUnknownPasskey = false
    /// Why identity's refusal leaves the registration pending, when it said so.
    var inconclusiveReason: RegistrationCheck.InconclusiveReason?
    /// The device's records couldn't be read when identity's "no such account" came.
    var recordsUnreadable = false
}

/// What identity's answer to `POST /register` says about the account.
enum RegistrationFinish: Equatable {
    /// Created: the registration token.
    case created(token: String)
    /// Refused before any account write. `reportsPasskey`: whether the new passkey may be reported as
    /// unknown. A refusal identity could in principle give after the write reports nothing yet.
    case refused(reportsPasskey: Bool)
    /// 403: the App Attest ticket is gone (expired, missing or spent) before any write. Reported, and
    /// the whole ceremony runs once more.
    case ticketRefused
    /// The answer doesn't say whether the account exists; a sign-in with the new passkey finds out.
    /// `created`: identity said it does (500 `registered`).
    case unknown(created: Bool)
}

extension ArkavoClient {
    /// How long after `POST /register` ended a 404 for its passkey can still be followed by the
    /// account's creation: identity's 60 s request deadline, its retries within it, and margin.
    nonisolated static let registrationCommitWindow: TimeInterval = 90

    /// identity's 401 for a name an account already holds (authnz-rs `AccountExistsAuthRequired`).
    nonisolated static let accountExistsText = "Account exists; authenticate (X-Auth-Token) to add a passkey"

    /// Classifies identity's answer to `POST /register` by what it says about the account
    /// (authnz-rs `docs/app-attest-preflight-contract.md`, "What a `POST /register` answer says").
    /// An answer that means nothing was stored, on every identity version, is a refusal and reports
    /// the passkey; anything else, including an answer from a version that doesn't exist yet, is
    /// `unknown`, and a sign-in decides.
    ///
    /// Two answers mean "not stored" only from identity 0.53.1, so they are judged as before it: a
    /// 401 `CWT error` could follow a stored passkey (`unknown`), and a 401 `Account exists…` could
    /// follow a retried write that stored it, so it is a refusal that keeps the passkey.
    nonisolated static func registrationFinish(status: Int, body: Data, token: String?) -> RegistrationFinish {
        let text = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case 200 ... 299:
            if let token, !token.isEmpty { return .created(token: token) }
            return .unknown(created: false)
        // The WebAuthn check, or the body refused before identity reads it.
        case 400, 415, 422:
            return .refused(reportsPasskey: true)
        case 403:
            return .ticketRefused
        // A lost race for the handle: the transaction's idempotency token makes a retried write
        // succeed, so this never follows a stored account.
        case 409:
            return .refused(reportsPasskey: true)
        case 429 where errorCode(from: body) == "rate_limited":
            return .refused(reportsPasskey: true)
        // Identity 0.52.0 sends the first without a colon or detail.
        case 500 where text == "Deserializing Session failed" || text.hasPrefix("Deserializing Session failed:")
            || text.hasPrefix("Session operation failed:"):
            return .refused(reportsPasskey: true)
        case 401 where text == accountExistsText:
            return .refused(reportsPasskey: false)
        case 500 where errorCode(from: body) == "registered":
            return .unknown(created: true)
        // Includes 500 `Corrupt Session`: a repeated delivery of a request that stored the account
        // gets it too.
        default:
            return .unknown(created: false)
        }
    }

    /// How much longer than its window a passkey whose account identity said it created stays unreportable.
    /// A 404 for it then means the account is gone, not that its creation is still landing.
    nonisolated static let createdAccountGrace: TimeInterval = 24 * 60 * 60

    /// Whether identity's 404 `Unknown Passkey` is final at `now`: always for a passkey no registration
    /// left unconfirmed; for one that did, from its `notBefore`, or, once identity said created, a day
    /// after it. No record keeps a passkey unreportable for longer.
    nonisolated static func unknownPasskeyIsFinal(_ record: UnconfirmedRegistration?, at now: Date) -> Bool {
        guard let record else { return true }
        return now >= finalAfter(record)
    }

    /// From when identity's 404 for `record`'s passkey is final.
    nonisolated static func finalAfter(_ record: UnconfirmedRegistration) -> Date {
        record.notBefore.addingTimeInterval(record.created ? createdAccountGrace : 0)
    }

    /// The longest wait a `retryAfter` asks for, counted from when it is given (in `PendingRegistration`
    /// and in `ArkavoError.registrationUnconfirmed`). It bounds a long `Retry-After` from identity and
    /// a device clock that was ahead when a registration was recorded. Only the wait an app shows is
    /// bounded: until a passkey's own time comes, a "no such account" for it still reports nothing.
    public nonisolated static let maxReportedRetryWait: TimeInterval = 5 * 60

    /// The longest `Retry-After` a sign-in's 503 `registration_pending` holds a passkey for. identity
    /// asks for far less; a longer one is held to this.
    nonisolated static let maxStoredRetryAfter: TimeInterval = maxReportedRetryWait

    /// How far ahead of now a record's `notBefore` can be when written: the commit window after a
    /// registration's answer, or the longest held `Retry-After`. A record that says later was written
    /// while the device's clock was ahead; it is brought back to this when read.
    nonisolated static var maxRecordHold: TimeInterval { max(registrationCommitWindow, maxStoredRetryAfter) }

    /// A `Retry-After` in delta-seconds (ASCII digits only), held to `maxStoredRetryAfter`. nil when
    /// it is missing or isn't delta-seconds: an HTTP-date, a fraction, a sign, `inf` or `nan`.
    nonisolated static func retryAfterSeconds(_ value: String?) -> TimeInterval? {
        guard let text = value?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
              text.utf8.allSatisfy({ (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) })
        else { return nil }
        // Too many digits for an Int is still a (very long) wait.
        guard let seconds = Int(text) else { return maxStoredRetryAfter }
        return min(TimeInterval(seconds), maxStoredRetryAfter)
    }

    /// `records`, with any `notBefore` more than `maxRecordHold` after `now` brought back to it.
    nonisolated static func heldToClock(_ records: [UnconfirmedRegistration], now: Date) -> [UnconfirmedRegistration] {
        let latest = now.addingTimeInterval(maxRecordHold)
        return records.map { record in
            var record = record
            if !(record.notBefore <= latest) { record.notBefore = latest }
            return record
        }
    }

    /// The `ArkavoError.authenticationFailed` text when identity created the account but its registration
    /// token names no account, which identity's contract rules out. The account exists: ask for a
    /// passkey sign-in, never "registration failed".
    public nonisolated static let registrationTokenNamesNoAccount = "The registration token names no account"

    /// The `ArkavoError.authenticationFailed` text when a sign-in that confirmed a registration
    /// (`confirmRegistration`, or `registerAccount`'s own) got a token that names no account, which
    /// identity's contract rules out. The account exists and the registration is no longer pending: ask
    /// for a passkey sign-in.
    public nonisolated static let signInTokenNamesNoAccount = "The sign-in token names no account"

    /// The `retryAfter` to give for a registration whose 404 is final from `notBefore`: not before
    /// `now`, and at most `maxReportedRetryWait` after it.
    nonisolated static func reportedRetryAfter(_ notBefore: Date, now: Date) -> Date {
        min(max(notBefore, now), now.addingTimeInterval(maxReportedRetryWait))
    }

    // MARK: - Records

    /// What is known of a passkey's registration.
    enum UnconfirmedLookup: Equatable {
        /// Left unconfirmed: the latest `notBefore` and any `created` this client or the keychain holds.
        case record(UnconfirmedRegistration)
        /// No registration left it unconfirmed.
        case none
        /// The keychain's records can't be read, and this client holds none for it.
        case unreadable
    }

    /// The device's records, nil when they can't be read. A record written while the device's clock was
    /// ahead says it may not be reported until long after any registration could still create its account;
    /// it is brought back to `maxRecordHold` from now and saved, so it ends then. This client's own copies
    /// are brought back the same way.
    func storedUnconfirmed() -> [UnconfirmedRegistration]? {
        let now = passkeySessions.now()
        unconfirmedInMemory = Self.heldToClock(unconfirmedInMemory, now: now)
        guard let stored = credentialStore.unconfirmedRegistrations() else { return nil }
        let held = Self.heldToClock(stored, now: now)
        if held != stored { credentialStore.saveUnconfirmedRegistrations(held) }
        return held
    }

    func lookupUnconfirmed(_ credentialID: Data) -> UnconfirmedLookup {
        let stored = storedUnconfirmed()
        let matching = (unconfirmedInMemory + (stored ?? [])).filter { $0.credentialID == credentialID }
        guard var record = matching.first else { return stored == nil ? .unreadable : .none }
        for other in matching.dropFirst() {
            record.notBefore = max(record.notBefore, other.notBefore)
            record.created = record.created || other.created
            // ArkavoKit 0.32.0 drops these when it rewrites the list; any copy that kept them has them right.
            record.handle = record.handle ?? other.handle
            record.startedAt = record.startedAt ?? other.startedAt
            record.app = record.app ?? other.app
        }
        return .record(record)
    }

    func unconfirmedRegistration(_ credentialID: Data) -> UnconfirmedRegistration? {
        if case let .record(record) = lookupUnconfirmed(credentialID) { return record }
        return nil
    }

    /// Keeps `record`, replacing one for the same passkey. At most the latest eight are kept.
    func rememberUnconfirmed(_ record: UnconfirmedRegistration) {
        func replacing(_ records: [UnconfirmedRegistration]) -> [UnconfirmedRegistration] {
            Array((records.filter { $0.credentialID != record.credentialID } + [record]).suffix(8))
        }
        unconfirmedInMemory = replacing(unconfirmedInMemory)
        // Records that can't be read are left as they are: writing over them would end other
        // passkeys' windows early. This client still holds `record`.
        guard let stored = storedUnconfirmed() else { return }
        credentialStore.saveUnconfirmedRegistrations(replacing(stored))
    }

    func forgetUnconfirmed(_ credentialID: Data) {
        unconfirmedInMemory.removeAll { $0.credentialID == credentialID }
        guard let records = storedUnconfirmed() else { return }
        let kept = records.filter { $0.credentialID != credentialID }
        if kept.count != records.count { credentialStore.saveUnconfirmedRegistrations(kept) }
    }

    /// Whether this app ran `record`'s registration; nil when that isn't known.
    func isThisApp(_ record: UnconfirmedRegistration) -> Bool? {
        guard let app = record.app, let appIdentifier else { return nil }
        return app == appIdentifier
    }

    /// The registration `confirmRegistration()` checks and `pendingRegistration()` describes: the one
    /// this app started latest (by `startedAt`, since a sign-in's 503 can move a record to the end of the
    /// list); failing that, as in 0.32.0, this client's latest, then the keychain's. A registration this
    /// client is still waiting on is never offered.
    private func selectedUnconfirmed() -> UnconfirmedLookup {
        let notInFlight = { (records: [UnconfirmedRegistration]) in
            records.filter { !self.registrationsInFlight.contains($0.credentialID) }
        }
        let stored = storedUnconfirmed().map(notInFlight)
        let inMemory = notInFlight(unconfirmedInMemory)
        let candidates = (stored ?? []) + inMemory
        var latestOwn: UnconfirmedRegistration?
        for record in candidates where isThisApp(record) == true {
            if let best = latestOwn, (record.startedAt ?? .distantPast) < (best.startedAt ?? .distantPast) { continue }
            latestOwn = record
        }
        guard let pick = latestOwn ?? inMemory.last ?? stored?.last else {
            return stored == nil ? .unreadable : .none
        }
        return lookupUnconfirmed(pick.credentialID)
    }

    /// The registration `confirmRegistration()` would check, read without a passkey sheet: nil when
    /// no registration is unconfirmed. See `PendingRegistration` for how to gate account creation on it.
    ///
    /// Prefers the latest registration this app started; failing that, any Arkavo app's on this device
    /// (`isThisApp` false or nil).
    ///
    /// - Throws: `PendingRegistrationUnreadable` when the device's records can't be read and this
    ///   client holds none. Not the same as nil: ask again later.
    public func pendingRegistration() throws -> PendingRegistration? {
        switch selectedUnconfirmed() {
        case .none:
            return nil
        case .unreadable:
            throw PendingRegistrationUnreadable()
        case let .record(record):
            return PendingRegistration(
                id: record.credentialID.base64URLEncodedString(),
                retryAfter: Self.reportedRetryAfter(record.notBefore, now: passkeySessions.now()),
                finalAfter: Self.finalAfter(record),
                identityCreated: record.created,
                handle: record.handle,
                startedAt: record.startedAt,
                isThisApp: isThisApp(record)
            )
        }
    }

    // MARK: - Recovery

    /// The record of a registration whose `POST /register` is sent at `sentAt`, written before it is sent.
    /// Until identity's answer settles it, its window runs `maxRecordHold` from the send.
    func rememberRegistrationSent(_ credentialID: Data, handle: String, sentAt: Date) {
        rememberUnconfirmed(UnconfirmedRegistration(
            credentialID: credentialID,
            notBefore: sentAt.addingTimeInterval(Self.maxRecordHold),
            created: false,
            handle: handle,
            startedAt: sentAt,
            app: appIdentifier
        ))
    }

    /// The record of a registration whose answer, at `endedAt`, left its account unsettled: its window
    /// runs `registrationCommitWindow` from the answer.
    func rememberRegistrationAnswered(_ credentialID: Data, handle: String, sentAt: Date, endedAt: Date,
                                      created: Bool = false) {
        rememberUnconfirmed(UnconfirmedRegistration(
            credentialID: credentialID,
            notBefore: endedAt.addingTimeInterval(Self.registrationCommitWindow),
            created: created,
            handle: handle,
            startedAt: sentAt,
            app: appIdentifier
        ))
    }

    /// Sends a registration's `POST /register`; while it waits, the passkey is in `registrationsInFlight`.
    func sendRegistration(_ request: URLRequest, credentialID: Data) async throws -> (Data, URLResponse) {
        registrationsInFlight.insert(credentialID)
        defer { registrationsInFlight.remove(credentialID) }
        return try await httpData(request)
    }

    /// Finds out, with a sign-in limited to the new passkey, whether a registration whose answer said
    /// nothing created its account. `startedAt` is when `POST /register` was sent, and `endedAt` when it
    /// answered or failed.
    ///
    /// - Returns: the account, signed in, when it exists.
    /// - Throws: `registrationUnconfirmed` while that can't be known; `failure`, the registration's
    ///   own error, once identity's 404 is final (the passkey reported first).
    func recoverRegistration(credentialID: Data, handle: String, startedAt: Date, endedAt: Date, created: Bool,
                             failure: Error) async throws -> (Registration, signInToken: String) {
        rememberRegistrationAnswered(credentialID, handle: handle, sentAt: startedAt, endedAt: endedAt, created: created)
        guard !Task.isCancelled else { throw unconfirmed(credentialID) }
        do {
            return try await signInUnconfirmed(credentialID)
        } catch ArkavoError.unknownPasskey {
            throw failure
        }
    }

    /// Signs in with the passkey of a registration left unconfirmed, to find out whether its account
    /// exists. The sheet offers only that passkey, so there is one prompt and no account picker.
    ///
    /// Call it from the `retryAfter` of the `registrationUnconfirmed` that `registerAccount` threw, or of
    /// `pendingRegistration()`; earlier, it can still succeed, and a "no such account" is not yet final.
    /// On success, the app goes on as after `registerAccount`.
    ///
    /// It checks the registration `pendingRegistration()` describes: the latest this app started, or
    /// failing that the latest any Arkavo app on this device left unconfirmed.
    ///
    /// - Returns: the account, ending signed in like `registerAccount`.
    /// - Throws: `ASAuthorizationError` (`.canceled`) unchanged when the person closes the sheet (from
    ///   0.33.0; 0.32.0 threw `registrationUnconfirmed`); `registrationUnconfirmed` again while it can't
    ///   be known (no answer, or a "no such account" before `retryAfter`); `unknownPasskey` once
    ///   identity says finally that the account was never created (the passkey is reported to the
    ///   system first, and the registration can be tried again); `invalidState`, with no sheet, when no
    ///   registration is unconfirmed, when the device's records can't be read and this client holds
    ///   none (`pendingRegistration()` tells this case apart), or while `deleteAccount` runs. The
    ///   registration stays unconfirmed after any error but `unknownPasskey`.
    public func confirmRegistration() async throws -> Registration {
        guard !isDeletingAccount else { throw ArkavoError.invalidState }
        guard case let .record(record) = selectedUnconfirmed() else { throw ArkavoError.invalidState }
        return try await signInUnconfirmed(record.credentialID, passingCancel: true).0
    }

    /// `confirmRegistration()` for one registration: the one `pending` describes, never another.
    ///
    /// The account it returns is the one that registration created. Its `handle` is the name identity's
    /// sign-in gives, which is the name the registration asked for (`pending.handle`) and is there even
    /// when `pending.handle` is nil (a record ArkavoKit 0.32.0 wrote).
    ///
    /// - Throws: as `confirmRegistration()`; `invalidState`, with no sheet, also when that registration
    ///   is no longer unconfirmed (it was confirmed, or found final, in the meantime).
    public func confirmRegistration(_ pending: PendingRegistration) async throws -> Registration {
        guard !isDeletingAccount else { throw ArkavoError.invalidState }
        guard let credentialID = unconfirmedCredentialID(pending) else { throw ArkavoError.invalidState }
        return try await signInUnconfirmed(credentialID, passingCancel: true).0
    }

    /// `confirmRegistration(_:)`, answering with what it found and, when it couldn't tell, why. The sheet
    /// and the requests are the same, and so is what happens to the registration and its passkey. One
    /// answer differs: identity's final "no such account" while the device's records can't be read
    /// reports nothing, so it is `.inconclusive(.notFinalYet)` here, where `confirmRegistration(_:)`
    /// throws `unknownPasskey`.
    ///
    /// - Returns: `.confirmed` with the account, ending signed in like `registerAccount`; `.noAccount`
    ///   once identity says finally that the account was never created (the passkey already reported to
    ///   the system, and the registration forgotten); `.inconclusive` while it can't be known, with the
    ///   reason. See `RegistrationCheck`.
    /// - Throws: `ASAuthorizationError` (`.canceled`) unchanged when the person closes the sheet;
    ///   `invalidState`, with no sheet, as `confirmRegistration(_:)` throws it. In the case identity's
    ///   contract rules out, an account whose sign-in token names no account, `authenticationFailed`
    ///   with `signInTokenNamesNoAccount`, as `confirmRegistration(_:)`: the account exists, so ask for a
    ///   passkey sign-in.
    public func checkRegistration(_ pending: PendingRegistration) async throws -> RegistrationCheck {
        guard !isDeletingAccount else { throw ArkavoError.invalidState }
        guard let credentialID = unconfirmedCredentialID(pending) else { throw ArkavoError.invalidState }
        let answer = RegistrationSignInAnswer()
        let reply: AuthenticationReply
        do {
            reply = try await passkeyCeremony(account: nil, onlyCredential: credentialID, answer: answer)
        } catch let error as ASAuthorizationError where error.code == .canceled {
            throw error
        } catch {
            if answer.reportedUnknownPasskey { return .noAccount }
            var retryAfter = unconfirmedRetryAfter(credentialID)
            if answer.recordsUnreadable {
                retryAfter = max(retryAfter, passkeySessions.now().addingTimeInterval(Self.unreadableRecordsWait))
            }
            return .inconclusive(reason: answer.inconclusiveReason ?? Self.inconclusiveReason(of: error),
                                 retryAfter: retryAfter)
        }
        return .confirmed(try await signedInUnconfirmed(credentialID, reply).0)
    }

    /// Why a check's sign-in that ended in `error` couldn't tell, when neither identity's answer nor the
    /// sheet said: `unreachable` only for a failure that means no answer came, `passkeySheetFailed` for
    /// the sheet's own error, and anything else `identityError`.
    nonisolated static func inconclusiveReason(of error: Error) -> RegistrationCheck.InconclusiveReason {
        if let error = error as? URLError, noAnswerCodes.contains(error.code) { return .unreachable }
        if error is ASAuthorizationError { return .passkeySheetFailed }
        return .identityError
    }

    /// How long `checkRegistration(_:)` asks an app to wait when the device's records couldn't be read at
    /// identity's "no such account": the records, not identity, decide, so an immediate check can't tell more.
    public nonisolated static let unreadableRecordsWait: TimeInterval = 30

    /// The `URLError` codes for a request that got no answer: no connection, a lost or timed-out one, or a
    /// secure connection that couldn't be made (a captive portal's, for one). Others, such as a malformed
    /// response or a cancelled request, aren't classified as unreachable.
    nonisolated static let noAnswerCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost,
        .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .callIsActive, .secureConnectionFailed,
        .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
        .serverCertificateHasUnknownRoot,
    ]

    /// The registration `pending` describes, while it is still unconfirmed.
    private func unconfirmedCredentialID(_ pending: PendingRegistration) -> Data? {
        let records = (storedUnconfirmed() ?? []) + unconfirmedInMemory
        return records.first(where: { $0.credentialID.base64URLEncodedString() == pending.id })?.credentialID
    }

    /// `passingCancel`: a closed sheet throws `ASAuthorizationError` (`.canceled`) as it is, rather
    /// than `registrationUnconfirmed`.
    private func signInUnconfirmed(_ credentialID: Data, passingCancel: Bool = false) async throws -> (Registration, signInToken: String) {
        let reply: AuthenticationReply
        do {
            reply = try await passkeyCeremony(account: nil, onlyCredential: credentialID)
        } catch let error as ASAuthorizationError where passingCancel && error.code == .canceled {
            throw error
        } catch let error as ArkavoError {
            switch error {
            case .registrationUnconfirmed, .unknownPasskey:
                throw error
            default:
                throw unconfirmed(credentialID)
            }
        } catch {
            throw unconfirmed(credentialID)
        }
        return try await signedInUnconfirmed(credentialID, reply)
    }

    /// The account of a registration whose passkey identity signed in with `reply`.
    private func signedInUnconfirmed(_ credentialID: Data, _ reply: AuthenticationReply) async throws -> (Registration, signInToken: String) {
        // The account exists: identity signed its passkey in.
        forgetUnconfirmed(credentialID)
        guard let sub = CWTSubject.sub(fromToken: reply.token), let account = UUID(uuidString: sub) else {
            throw ArkavoError.authenticationFailed(Self.signInTokenNamesNoAccount)
        }
        let renewed = await passkeySessions.openAfterSignIn(token: reply.token, via: passkeySessionEndpoint)
        return (Registration(account: account, token: renewed?.token, expiresAt: renewed?.expiresAt, handle: reply.handle),
                reply.token)
    }

    private func unconfirmed(_ credentialID: Data) -> ArkavoError {
        .registrationUnconfirmed(retryAfter: unconfirmedRetryAfter(credentialID))
    }

    private func unconfirmedRetryAfter(_ credentialID: Data) -> Date {
        let now = passkeySessions.now()
        let notBefore = unconfirmedRegistration(credentialID)?.notBefore ?? now
        return Self.reportedRetryAfter(notBefore, now: now)
    }

    // MARK: - Answers to a sign-in

    /// identity's 404 `Unknown Passkey` for `credentialID`, at any sign-in whose finish was sent at
    /// `sentAt` (identity looked the passkey up after that). Final, it reports the passkey, forgets any
    /// record of it, and throws `unknownPasskey`. Not yet final (a registration left the passkey
    /// unconfirmed and its account may still be created), it reports nothing and throws
    /// `registrationUnconfirmed`. When the keychain's records can't be read, it reports nothing and
    /// throws `unknownPasskey`: a passkey is never reported on a guess. `answer` notes which it was.
    func refuseUnknownPasskey(_ credentialID: Data, sentAt: Date, answer: RegistrationSignInAnswer? = nil) async throws -> Never {
        let now = passkeySessions.now()
        switch lookupUnconfirmed(credentialID) {
        case let .record(record):
            guard Self.unknownPasskeyIsFinal(record, at: sentAt) else {
                print("ArkavoClient: unknown passkey of an unconfirmed registration; kept")
                answer?.inconclusiveReason = .notFinalYet
                throw ArkavoError.registrationUnconfirmed(retryAfter: Self.reportedRetryAfter(record.notBefore, now: now))
            }
        case .unreadable:
            print("ArkavoClient: unknown passkey, but unconfirmed registrations can't be read; not reported")
            answer?.inconclusiveReason = .notFinalYet
            answer?.recordsUnreadable = true
            throw ArkavoError.unknownPasskey
        case .none:
            break
        }
        await credentialReporter.reportUnknown(relyingPartyID: relyingPartyID, credentialID: credentialID)
        answer?.reportedUnknownPasskey = true
        forgetUnconfirmed(credentialID)
        throw ArkavoError.unknownPasskey
    }

    /// identity's 503 `registration_pending` (from 0.54.0), at any sign-in: a registration may still
    /// create the passkey's account. The passkey is kept, and its record waits at least `Retry-After`
    /// seconds (30 when absent or unreadable); throws `registrationUnconfirmed`. `answer` notes it.
    func refusePendingRegistration(_ credentialID: Data, retryAfter: String?, answer: RegistrationSignInAnswer? = nil) throws -> Never {
        answer?.inconclusiveReason = .pending
        let now = passkeySessions.now()
        let wait = Self.retryAfterSeconds(retryAfter) ?? 30
        var record = unconfirmedRegistration(credentialID)
            ?? UnconfirmedRegistration(credentialID: credentialID, notBefore: now, created: false)
        record.notBefore = max(record.notBefore, now.addingTimeInterval(wait))
        rememberUnconfirmed(record)
        print("ArkavoClient: the passkey's registration is still pending")
        throw ArkavoError.registrationUnconfirmed(retryAfter: Self.reportedRetryAfter(record.notBefore, now: now))
    }
}

import Foundation

/// A registration whose passkey was made but whose account isn't known to exist yet (#109).
///
/// While a record lasts, identity's 404 `Unknown Passkey` for its passkey is final only from
/// `notBefore`: until then identity may still be creating the account, and reporting the passkey
/// would remove the only one the account has.
struct UnconfirmedRegistration: Codable, Equatable, Sendable {
    let credentialID: Data
    /// From when identity's 404 for the passkey is final.
    var notBefore: Date
    /// identity said the account was created (500 `registered`): a 404 is final only a day after
    /// `notBefore` (`ArkavoClient.createdAccountGrace`).
    var created: Bool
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
        return now >= record.notBefore.addingTimeInterval(record.created ? createdAccountGrace : 0)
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

    func lookupUnconfirmed(_ credentialID: Data) -> UnconfirmedLookup {
        let stored = credentialStore.unconfirmedRegistrations()
        let matching = (unconfirmedInMemory + (stored ?? [])).filter { $0.credentialID == credentialID }
        guard var record = matching.first else { return stored == nil ? .unreadable : .none }
        for other in matching.dropFirst() {
            record.notBefore = max(record.notBefore, other.notBefore)
            record.created = record.created || other.created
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
        guard let stored = credentialStore.unconfirmedRegistrations() else { return }
        credentialStore.saveUnconfirmedRegistrations(replacing(stored))
    }

    func forgetUnconfirmed(_ credentialID: Data) {
        unconfirmedInMemory.removeAll { $0.credentialID == credentialID }
        guard let records = credentialStore.unconfirmedRegistrations() else { return }
        let kept = records.filter { $0.credentialID != credentialID }
        if kept.count != records.count { credentialStore.saveUnconfirmedRegistrations(kept) }
    }

    /// The latest registration left unconfirmed, by this client or, failing that, any on the keychain.
    private func latestUnconfirmed() -> UnconfirmedRegistration? {
        unconfirmedInMemory.last ?? credentialStore.unconfirmedRegistrations()?.last
    }

    // MARK: - Recovery

    /// Finds out, with a sign-in limited to the new passkey, whether a registration whose answer said
    /// nothing created its account. `endedAt` is when `POST /register` answered or failed.
    ///
    /// - Returns: the account, signed in, when it exists.
    /// - Throws: `registrationUnconfirmed` while that can't be known; `failure`, the registration's
    ///   own error, once identity's 404 is final (the passkey reported first).
    func recoverRegistration(credentialID: Data, endedAt: Date, created: Bool, failure: Error) async throws -> (Registration, signInToken: String) {
        rememberUnconfirmed(UnconfirmedRegistration(
            credentialID: credentialID,
            notBefore: endedAt.addingTimeInterval(Self.registrationCommitWindow),
            created: created
        ))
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
    /// Call it from the `retryAfter` of the `registrationUnconfirmed` that `registerAccount` threw;
    /// earlier, it can still succeed, and a "no such account" is not yet final. On success, the app
    /// goes on as after `registerAccount`.
    ///
    /// - Returns: the account, ending signed in like `registerAccount`.
    /// - Throws: `registrationUnconfirmed` again while it can't be known (a cancelled sheet, no
    ///   answer, or a "no such account" before `retryAfter`); `unknownPasskey` once identity says
    ///   finally that the account was never created (the passkey is reported to the system first, and
    ///   the registration can be tried again); `invalidState` when no registration is unconfirmed.
    public func confirmRegistration() async throws -> Registration {
        guard !isDeletingAccount else { throw ArkavoError.invalidState }
        guard let record = latestUnconfirmed() else { throw ArkavoError.invalidState }
        return try await signInUnconfirmed(record.credentialID).0
    }

    private func signInUnconfirmed(_ credentialID: Data) async throws -> (Registration, signInToken: String) {
        let reply: AuthenticationReply
        do {
            reply = try await passkeyCeremony(account: nil, onlyCredential: credentialID)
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
        // The account exists: identity signed its passkey in.
        forgetUnconfirmed(credentialID)
        guard let sub = CWTSubject.sub(fromToken: reply.token), let account = UUID(uuidString: sub) else {
            throw ArkavoError.authenticationFailed("The sign-in token names no account")
        }
        let renewed = await passkeySessions.openAfterSignIn(token: reply.token, via: passkeySessionEndpoint)
        return (Registration(account: account, token: renewed?.token, expiresAt: renewed?.expiresAt), reply.token)
    }

    private func unconfirmed(_ credentialID: Data) -> ArkavoError {
        let now = passkeySessions.now()
        let notBefore = unconfirmedRegistration(credentialID)?.notBefore ?? now
        return .registrationUnconfirmed(retryAfter: max(notBefore, now))
    }

    // MARK: - Answers to a sign-in

    /// identity's 404 `Unknown Passkey` for `credentialID`, at any sign-in whose finish was sent at
    /// `sentAt` (identity looked the passkey up after that). Final, it reports the passkey, forgets any
    /// record of it, and throws `unknownPasskey`. Not yet final (a registration left the passkey
    /// unconfirmed and its account may still be created), it reports nothing and throws
    /// `registrationUnconfirmed`. When the keychain's records can't be read, it reports nothing and
    /// throws `unknownPasskey`: a passkey is never reported on a guess.
    func refuseUnknownPasskey(_ credentialID: Data, sentAt: Date) async throws -> Never {
        let now = passkeySessions.now()
        switch lookupUnconfirmed(credentialID) {
        case let .record(record):
            guard Self.unknownPasskeyIsFinal(record, at: sentAt) else {
                print("ArkavoClient: unknown passkey of an unconfirmed registration; kept")
                throw ArkavoError.registrationUnconfirmed(retryAfter: max(record.notBefore, now))
            }
        case .unreadable:
            print("ArkavoClient: unknown passkey, but unconfirmed registrations can't be read; not reported")
            throw ArkavoError.unknownPasskey
        case .none:
            break
        }
        await credentialReporter.reportUnknown(relyingPartyID: relyingPartyID, credentialID: credentialID)
        forgetUnconfirmed(credentialID)
        throw ArkavoError.unknownPasskey
    }

    /// identity's 503 `registration_pending` (from 0.54.0), at any sign-in: a registration may still
    /// create the passkey's account. The passkey is kept, and its record waits at least `Retry-After`
    /// seconds (30 when absent or unreadable); throws `registrationUnconfirmed`.
    func refusePendingRegistration(_ credentialID: Data, retryAfter: String?) throws -> Never {
        let now = passkeySessions.now()
        let wait = retryAfter.flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }.map { max($0, 0) } ?? 30
        var record = unconfirmedRegistration(credentialID)
            ?? UnconfirmedRegistration(credentialID: credentialID, notBefore: now, created: false)
        record.notBefore = max(record.notBefore, now.addingTimeInterval(wait))
        rememberUnconfirmed(record)
        print("ArkavoClient: the passkey's registration is still pending")
        throw ArkavoError.registrationUnconfirmed(retryAfter: record.notBefore)
    }
}

import CryptoKit
import Foundation
import Security

// Passkey session renewal (authnz-rs #108, contract `docs/session-renewal.md`
// at 9f932af). A sign-in opens a session bound to a Secure Enclave key; a
// renewal trades the session's single-use credential, signed by that key, for
// a fresh auth token and the next credential.

/// A token from `ArkavoClient.renewSession()`. It is a passkey auth CWT like a
/// sign-in's, with entitlements read again, plus `auth_time`: it never counts
/// as a recent passkey assertion (adding a passkey and account deletion still
/// need a sign-in).
public struct RenewedSession: Sendable, Equatable {
    public let token: String
    /// When `token` expires.
    public let expiresAt: Date
    /// When the session ends, whatever renews it: 24 h after the passkey sign-in that opened it.
    public let sessionExpiresAt: Date

    public init(token: String, expiresAt: Date, sessionExpiresAt: Date) {
        self.token = token
        self.expiresAt = expiresAt
        self.sessionExpiresAt = sessionExpiresAt
    }
}

/// A new account from `ArkavoClient.registerAccount(handle:did:)`, and whether it ended signed in.
public struct Registration: Sendable, Equatable {
    /// The new account: the `sub` of its tokens.
    public let account: UUID
    /// The passkey auth token from the session's first renewal, at most an hour long, like a sign-in's;
    /// renew it with `renewSession()`. nil when the registration opened no session.
    public let token: String?
    /// When `token` expires.
    public let expiresAt: Date?
    /// The account's name: the one the registration asked for, or, when a sign-in confirmed the
    /// registration, the one identity's sign-in gave. ArkavoKit always sets it from 0.33.0.
    public let handle: String?

    /// Whether the registration opened this app's passkey session. When false, ask for a passkey
    /// sign-in before anything that needs a session.
    public var hasSession: Bool { token != nil }

    public init(account: UUID, token: String?, expiresAt: Date?) {
        self.init(account: account, token: token, expiresAt: expiresAt, handle: nil)
    }

    public init(account: UUID, token: String?, expiresAt: Date?, handle: String?) {
        self.account = account
        self.token = token
        self.expiresAt = expiresAt
        self.handle = handle
    }
}

/// `renewSession(expecting:)` refused: this app's passkey session isn't the expected account's. Nothing
/// was sent, and the session is unchanged. Don't write a token for `expected`; when `sessionAccount` is
/// nil, there is no session.
public struct PasskeySessionAccountMismatch: Error, Equatable, Sendable {
    public let expected: UUID
    public let sessionAccount: UUID?

    public init(expected: UUID, sessionAccount: UUID?) {
        self.expected = expected
        self.sessionAccount = sessionAccount
    }
}

/// Why `renewSession()` returned no token. `.noSession` and `.sessionEnded`
/// mean a passkey sign-in.
public enum PasskeySessionError: Error, Sendable, Equatable {
    /// This app holds no session: none was opened, it ended, or its device key no longer loads.
    case noSession
    /// The session is over and forgotten on this device.
    case sessionEnded(SessionEndReason)
    /// identity failed (500 or 503). The session is unchanged; a later renewal sends the same credential.
    case serverFailure
}

/// Why a session ended. The first seven are identity's `reason`s.
public enum SessionEndReason: String, Sendable, Equatable {
    case notFound = "not_found"
    case invalidProof = "invalid_proof"
    case invalidCredential = "invalid_credential"
    case reused
    case idle
    case expired
    case accountDeleted = "account_deleted"
    /// The request was sent and its answer lost. The credential may have
    /// rotated, so presenting it again could end the session as reused.
    case responseLost = "response_lost"
    /// An answer the contract does not describe, or a `reason` this client does not know.
    case unexpectedResponse = "unexpected_response"
}

/// The identity server and the transport a session call uses.
struct PasskeySessionEndpoint: Sendable {
    let identity: URL
    let send: @MainActor @Sendable (URLRequest) async throws -> (Data, URLResponse)
}

/// The messages the device key signs: UTF-8, lines joined by `\n`, no trailing newline.
enum PasskeySessionMessage {
    static func open(sub: String, cti: Data, publicKey: String) -> String {
        "arkavo-session-open-v1\n\(sub)\n\(cti.base64URLEncodedString())\n\(publicKey)"
    }

    static func refresh(sessionId: String, credential: String) -> String {
        "arkavo-session-refresh-v1\n\(sessionId)\n\(credential)"
    }

    static func signout(sessionId: String) -> String {
        "arkavo-session-signout-v1\n\(sessionId)"
    }
}

// MARK: - Device key

/// A session's P-256 device key.
protocol SessionDeviceKey: Sendable {
    /// The 65-byte uncompressed X9.63 point, `04 || x || y`.
    var publicKey: Data { get }
    /// What the store keeps to load the key again.
    var persistentForm: Data { get }
    /// ECDSA P-256 over SHA-256 of `message`, as raw `r || s` (64 bytes), not DER.
    func signature(for message: Data) throws -> Data
}

@MainActor
protocol SessionKeyFactory {
    func make() throws -> any SessionDeviceKey
    func restore(_ persistentForm: Data) throws -> any SessionDeviceKey
}

/// A Secure Enclave key: the private key never leaves the enclave. Its
/// persistent form is a blob that only this device's enclave can use.
struct SecureEnclaveSessionKey: SessionDeviceKey {
    let key: SecureEnclave.P256.Signing.PrivateKey

    var publicKey: Data { key.publicKey.x963Representation }
    var persistentForm: Data { key.dataRepresentation }

    func signature(for message: Data) throws -> Data {
        // CryptoKit's raw representation is r || s; SecKeyCreateSignature's would be DER.
        try key.signature(for: message).rawRepresentation
    }
}

struct SecureEnclaveSessionKeys: SessionKeyFactory {
    func make() throws -> any SessionDeviceKey {
        // Usable only while the device is unlocked, and only on this device.
        var accessControlError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [],
            &accessControlError
        ) else {
            throw accessControlError?.takeRetainedValue() ?? CryptoKitError.underlyingCoreCryptoError(error: Int32(errSecParam))
        }
        return SecureEnclaveSessionKey(key: try SecureEnclave.P256.Signing.PrivateKey(accessControl: accessControl))
    }

    func restore(_ persistentForm: Data) throws -> any SessionDeviceKey {
        SecureEnclaveSessionKey(key: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: persistentForm))
    }
}

// MARK: - Store

/// What this app keeps of its session.
struct PasskeySessionRecord: Codable, Equatable, Sendable {
    /// Lowercase, as the server formats it in the messages it verifies.
    var sessionId: String
    var credential: String
    var deviceKey: Data
    /// The `sub` of the token that opened the session.
    var account: String
    /// When the session was opened or last renewed, by this device's clock. nil in a record an earlier release kept.
    var renewedAt: Date? = nil
    /// identity's idle limit for the session, as its open stated it.
    var idleTimeoutSeconds: Int? = nil
    /// true once a renewal carrying `credential` was sent and its answer could not be read. identity may
    /// have rotated it, so it is never presented again: the next renewal ends the session without sending.
    var credentialSpent: Bool? = nil
}

/// A renewal's answer could not be read and the session was kept, as its `UnreadAnswerPolicy` says:
/// with its credential marked spent, or unchanged to present again.
struct UnreadRenewalAnswer: Error {}

@MainActor
protocol PasskeySessionStore {
    func load() -> PasskeySessionRecord?
    func save(_ record: PasskeySessionRecord) throws
    func delete()
}

/// One keychain item in this app's own access group, on this device only.
///
/// No `kSecAttrAccessGroup` is set, so the item goes to the app's default group:
/// the first entry of its keychain-access-groups, which is the app's own in both
/// Arkavo apps (`…com.arkavo.Arkavo`, `…com.arkavo.ArkavoCreator`). Each app
/// keeps its own session: the credential rotates on every use, so two apps
/// sharing one would race each other into `reused`. An item that lands in a
/// shared group (`com.arkavo.webauthn`, `.did`, `.handle`) is removed and the
/// save fails.
struct KeychainPasskeySessionStore: PasskeySessionStore {
    static let service = "com.arkavo.passkey-session"
    static let account = "session"
    static let sharedGroups = ["com.arkavo.webauthn", "com.arkavo.did", "com.arkavo.handle"]

    enum StoreError: Error {
        case status(OSStatus)
        case sharedGroup
    }

    private var itemQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    func load() -> PasskeySessionRecord? {
        var query = itemQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return try? JSONDecoder().decode(PasskeySessionRecord.self, from: data)
    }

    func save(_ record: PasskeySessionRecord) throws {
        let data = try JSONEncoder().encode(record)
        let updated = SecItemUpdate(itemQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw StoreError.status(updated) }

        var add = itemQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        add[kSecReturnAttributes as String] = true
        var attributes: AnyObject?
        let added = SecItemAdd(add as CFDictionary, &attributes)
        guard added == errSecSuccess else { throw StoreError.status(added) }
        let group = (attributes as? [String: Any])?[kSecAttrAccessGroup as String] as? String ?? ""
        if Self.sharedGroups.contains(where: { group.hasSuffix(".\($0)") }) {
            delete()
            throw StoreError.sharedGroup
        }
    }

    func delete() {
        SecItemDelete(itemQuery as CFDictionary)
    }
}

// MARK: - Sessions

/// This app's passkey session. Opens, renewals, sign-outs and discards run one
/// at a time per process, and concurrent renewals share one request: two
/// renewals with one credential would end the session as reused.
///
/// Logs carry statuses and reasons only: never a token, credential, key,
/// signature or session id.
@MainActor
final class PasskeySessions {
    static let shared = PasskeySessions(store: KeychainPasskeySessionStore(), keys: SecureEnclaveSessionKeys())

    let store: any PasskeySessionStore
    let keys: any SessionKeyFactory
    /// This device's clock.
    let now: @MainActor () -> Date
    /// identity's clock minus this device's, in seconds, from the last game-token answer that told it.
    var identityClockOffset: Int64 = 0
    /// The last operation queued; the next one starts after it.
    private var last: Task<Void, Never>?
    /// The renewal queued or running, which later callers share.
    private var renewal: (id: Int, task: Task<RenewedSession, Error>, policy: UnreadAnswerPolicy)?
    private var renewalCount = 0

    /// Open and sign-out answers bound how long a sign-in or sign-out waits.
    private static let shortTimeout: TimeInterval = 15

    init(store: any PasskeySessionStore, keys: any SessionKeyFactory, now: @escaping @MainActor () -> Date = { Date() }) {
        self.store = store
        self.keys = keys
        self.now = now
    }

    /// Runs `operation` after every operation queued before it.
    private func serialized<T: Sendable>(_ operation: @escaping @MainActor () async -> T) async -> T {
        let previous = last
        let task = Task { @MainActor in
            await previous?.value
            return await operation()
        }
        last = Task { _ = await task.value }
        return await task.value
    }

    /// Returns once every operation queued so far has finished. A caller that only reads the session
    /// waits here, so it never reads between an open's forgetting the old session and keeping the new one.
    func settled() async {
        await last?.value
    }

    // MARK: Open

    /// Opens a session with `token`, a passkey auth CWT that `POST /authenticate`
    /// returned at most 300 s ago, replacing (and signing out) the session this
    /// app held. Never throws: false means no session, and the next expiry asks
    /// for the passkey.
    @discardableResult
    func open(token: String, via endpoint: PasskeySessionEndpoint) async -> Bool {
        await serialized { await self.performOpen(token: token, via: endpoint) }
    }

    private func performOpen(token: String, via endpoint: PasskeySessionEndpoint) async -> Bool {
        guard let prepared = await prepareOpen(token: token, via: endpoint) else { return false }
        return await sendOpen(prepared, via: endpoint) == .opened
    }

    /// An open ready to send: its request carries the token, the device key's public key and its proof.
    private struct PreparedOpen {
        let account: String
        let key: any SessionDeviceKey
        let request: URLRequest
    }

    /// What one `POST /session` came to.
    private enum OpenAttempt {
        case opened
        /// No answer, or a 5xx: the same request may be sent again.
        case retryable
        /// Refused, or an answer that may have opened a session this app cannot keep: sending again cannot help.
        case refused
    }

    /// Signs out the session this app held and makes the new session's device key and proof. nil, with
    /// nothing sent and the old session kept, when the token names no `sub` and `cti`.
    private func prepareOpen(token: String, via endpoint: PasskeySessionEndpoint) async -> PreparedOpen? {
        guard let claims = CWTSubject.subjectAndID(fromToken: token) else {
            print("PasskeySessions.open: the token names no sub and cti; no session opened")
            return nil
        }
        await performEnd(via: endpoint)
        let key: any SessionDeviceKey
        let publicKey: String
        let proof: Data
        do {
            key = try keys.make()
            publicKey = key.publicKey.base64URLEncodedString()
            let message = PasskeySessionMessage.open(sub: claims.sub, cti: claims.cti, publicKey: publicKey)
            proof = try key.signature(for: Data(message.utf8))
        } catch {
            print("PasskeySessions.open: no Secure Enclave key; no session")
            return nil
        }

        var request = Self.post("session", ["publicKey": publicKey, "proof": proof.base64URLEncodedString()], at: endpoint)
        request.setValue(token, forHTTPHeaderField: "X-Auth-Token")
        request.timeoutInterval = Self.shortTimeout
        return PreparedOpen(account: claims.sub, key: key, request: request)
    }

    private func sendOpen(_ prepared: PreparedOpen, via endpoint: PasskeySessionEndpoint) async -> OpenAttempt {
        guard let (data, status) = try? await Self.send(prepared.request, via: endpoint) else {
            print("PasskeySessions.open: no answer; no session")
            return .retryable
        }
        if (500...599).contains(status) {
            print("PasskeySessions.open: status=\(status); no session")
            return .retryable
        }
        guard status == 201,
              let opened = try? JSONDecoder().decode(OpenReply.self, from: data),
              let sessionId = UUID(uuidString: opened.sessionId)?.uuidString.lowercased()
        else {
            print("PasskeySessions.open: status=\(status); no session")
            return .refused
        }
        do {
            try store.save(PasskeySessionRecord(
                sessionId: sessionId,
                credential: opened.credential,
                deviceKey: prepared.key.persistentForm,
                account: prepared.account,
                renewedAt: now(),
                idleTimeoutSeconds: opened.idleTimeoutSeconds
            ))
        } catch {
            print("PasskeySessions.open: the session could not be kept: \(Self.describe(error))")
            return .refused
        }
        print("PasskeySessions.open: opened")
        return .opened
    }

    // MARK: After registration

    /// How many times a registration's open, and its first renewal, are sent at most.
    static let registrationAttempts = 3
    /// How long after `POST /register` answered its open is still retried. identity accepts the
    /// registration for 300 s from its `iat`, a little before that answer arrived.
    static let registrationOpenWindow: TimeInterval = 270
    /// The pause before sending a registration's open or first renewal again.
    static let registrationRetryDelay: TimeInterval = 2
    /// Waits between retries; a test makes it move the clock instead.
    var pause: @MainActor (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Ends a registration as a passkey sign-in ends (authnz-rs #183, `docs/session-renewal.md`
    /// "After registration"): opens a session with the registration token, then renews it at once
    /// for an ordinary passkey auth token, which the app uses from then on.
    ///
    /// `registeredAt` is when `POST /register` answered, by this device's clock.
    ///
    /// nil when no session came of it, and then none is kept: the app asks for a passkey sign-in
    /// before anything that needs a session, and never uses the registration token.
    func openAfterRegistration(token: String, registeredAt: Date, via endpoint: PasskeySessionEndpoint) async -> RenewedSession? {
        let opened = await serialized {
            await self.performRegistrationOpen(token: token, registeredAt: registeredAt, via: endpoint)
        }
        guard opened else { return nil }
        return await firstRenewal(via: endpoint)
    }

    /// Ends a registration that was confirmed by a passkey sign-in (#109) as `openAfterRegistration`
    /// ends one: opens a session with the sign-in's token (sent once, as for any sign-in), then renews
    /// it at once, so the registration hands out a token from the session's first renewal either way.
    /// nil when no session came of it.
    func openAfterSignIn(token: String, via endpoint: PasskeySessionEndpoint) async -> RenewedSession? {
        guard await open(token: token, via: endpoint) else { return nil }
        return await firstRenewal(via: endpoint)
    }

    /// The open, sent again with the same token, key and proof after no answer or a 5xx, while the
    /// registration is young enough. A 409 means an earlier attempt opened the session and its answer
    /// was lost; that session's credential cannot be recovered.
    private func performRegistrationOpen(token: String, registeredAt: Date, via endpoint: PasskeySessionEndpoint) async -> Bool {
        guard let prepared = await prepareOpen(token: token, via: endpoint) else { return false }
        var attempt = 1
        while true {
            switch await sendOpen(prepared, via: endpoint) {
            case .opened:
                return true
            case .refused:
                return false
            case .retryable:
                guard attempt < Self.registrationAttempts else {
                    print("PasskeySessions.open: no session after \(attempt) attempts")
                    return false
                }
                await pause(Self.registrationRetryDelay)
                guard now().timeIntervalSince(registeredAt) < Self.registrationOpenWindow else {
                    print("PasskeySessions.open: the registration is too old to retry; no session")
                    return false
                }
                attempt += 1
            }
        }
    }

    /// The renewal right after a registration's open, sent again with the same credential after no
    /// answer or a 5xx. Should a lost answer have rotated the credential, identity ends the session as
    /// `reused`. A session that gives no token is signed out and forgotten, so none is kept without one.
    private func firstRenewal(via endpoint: PasskeySessionEndpoint) async -> RenewedSession? {
        attempts: for attempt in 1...Self.registrationAttempts {
            do {
                let renewed = try await renew(via: endpoint, onUnreadAnswer: .keepCredential)
                guard store.load() != nil else {
                    // The next credential could not be kept: the token has no session behind it.
                    return nil
                }
                return renewed
            } catch PasskeySessionError.serverFailure, is URLError, is UnreadRenewalAnswer {
                // The session and its credential are unchanged: send them again.
            } catch {
                // Ended, gone, or the device key cannot sign.
                break attempts
            }
            if attempt < Self.registrationAttempts { await pause(Self.registrationRetryDelay) }
        }
        print("PasskeySessions.renew: no token after the registration's open; session signed out")
        await end(via: endpoint)
        return nil
    }

    // MARK: Renew

    /// Trades the session's credential for a fresh token, and keeps the next
    /// credential before returning. Writes no token.
    ///
    /// An answer that cannot be read (lost, or one the contract does not describe) ends the session,
    /// because the credential may have rotated, unless `onUnreadAnswer` says otherwise.
    ///
    /// - Throws: `PasskeySessionError`; `UnreadRenewalAnswer` when `onUnreadAnswer` kept the session;
    ///   or, with the session unchanged, the `URLError` of a request that never left the device, or the
    ///   device key's signing error.
    func renew(via endpoint: PasskeySessionEndpoint, onUnreadAnswer policy: UnreadAnswerPolicy = .endSession) async throws -> RenewedSession {
        // A renewal that must end the session on an unread answer never shares one that would keep it:
        // it runs after, with whatever credential that one left.
        if let renewal, policy.keepsSession || !renewal.policy.keepsSession { return try await renewal.task.value }
        let previous = last
        renewalCount += 1
        let id = renewalCount
        let task = Task { @MainActor in
            await previous?.value
            defer { if self.renewal?.id == id { self.renewal = nil } }
            return try await self.performRenewal(via: endpoint, policy: policy)
        }
        renewal = (id, task, policy)
        last = Task { _ = try? await task.value }
        return try await task.value
    }

    /// What a renewal does when it was sent and its answer cannot be read.
    enum UnreadAnswerPolicy {
        /// End the session: the credential may have rotated.
        case endSession
        /// Keep the session with its credential marked spent, and throw `UnreadRenewalAnswer`: the session
        /// still signs, and the next renewal ends it without presenting that credential. For a renewal
        /// nothing asked for yet (a game-token mint's early one).
        case spendCredential
        /// After a lost answer only, keep the session and its credential to present again, and throw
        /// `UnreadRenewalAnswer`; should the lost answer have rotated it, identity ends the session as
        /// `reused`. For a registration's first renewal, which the contract retries. Any other unread
        /// answer ends the session.
        case keepCredential

        var keepsSession: Bool { self != .endSession }
    }

    private func performRenewal(via endpoint: PasskeySessionEndpoint, policy: UnreadAnswerPolicy) async throws -> RenewedSession {
        guard var record = store.load() else { throw PasskeySessionError.noSession }
        if record.credentialSpent == true {
            // An earlier renewal's answer was never read: this credential is not presented again.
            throw ended(.responseLost)
        }
        guard let key = try? keys.restore(record.deviceKey) else {
            print("PasskeySessions.renew: the device key no longer loads; session forgotten")
            store.delete()
            throw PasskeySessionError.noSession
        }
        let message = PasskeySessionMessage.refresh(sessionId: record.sessionId, credential: record.credential)
        let signature = try key.signature(for: Data(message.utf8))
        var request = Self.post("session/refresh", [
            "sessionId": record.sessionId,
            "credential": record.credential,
            "signature": signature.base64URLEncodedString(),
        ], at: endpoint)
        if policy == .keepCredential {
            // A registration waits on it, and sends it again rather than wait long.
            request.timeoutInterval = Self.shortTimeout
        }

        let data: Data
        let status: Int
        do {
            (data, status) = try await Self.send(request, via: endpoint)
        } catch let error as URLError where Self.neverSent(error) {
            print("PasskeySessions.renew: not sent (\(error.code.rawValue)); session kept")
            throw error
        } catch {
            throw unread(.responseLost, record, policy: policy)
        }

        switch status {
        case 200:
            guard let reply = try? JSONDecoder().decode(RefreshReply.self, from: data) else {
                throw unread(.unexpectedResponse, record, policy: policy)
            }
            record.credential = reply.credential
            record.renewedAt = now()
            do {
                try store.save(record)
            } catch {
                // The old credential is spent and the next is lost: no renewal can follow, so sign the
                // session out (the signature covers only its id) and keep nothing that would present it.
                print("PasskeySessions.renew: the next credential could not be kept: \(Self.describe(error)); signing out")
                await signOut(record, via: endpoint)
            }
            print("PasskeySessions.renew: renewed")
            return RenewedSession(
                token: reply.token,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(reply.expiresAt)),
                sessionExpiresAt: Date(timeIntervalSince1970: TimeInterval(reply.sessionExpiresAt))
            )
        case 401:
            let refusal = try? JSONDecoder().decode(Refusal.self, from: data)
            guard refusal?.error == "session_ended", let wire = refusal?.reason else {
                throw unread(.unexpectedResponse, record, policy: policy)
            }
            throw ended(SessionEndReason(rawValue: wire).flatMap(Self.serverReason) ?? .unexpectedResponse)
        case 500, 503:
            print("PasskeySessions.renew: status=\(status); session kept")
            throw PasskeySessionError.serverFailure
        default:
            print("PasskeySessions.renew: status=\(status)")
            throw unread(.unexpectedResponse, record, policy: policy)
        }
    }

    /// A renewal was sent and its answer could not be read. Does what `policy` says; when a spent
    /// credential cannot be saved the session ends after all.
    private func unread(_ reason: SessionEndReason, _ record: PasskeySessionRecord, policy: UnreadAnswerPolicy) -> Error {
        switch policy {
        case .endSession:
            return ended(reason)
        case .keepCredential:
            guard reason == .responseLost else { return ended(reason) }
            print("PasskeySessions.renew: answer unread (\(reason.rawValue)); session and credential kept")
            return UnreadRenewalAnswer()
        case .spendCredential:
            break
        }
        var spent = record
        spent.credentialSpent = true
        do {
            try store.save(spent)
        } catch {
            return ended(reason)
        }
        print("PasskeySessions.renew: answer unread (\(reason.rawValue)); session kept, credential spent")
        return UnreadRenewalAnswer()
    }

    /// Forgets the session and returns the error that says why.
    private func ended(_ reason: SessionEndReason) -> PasskeySessionError {
        print("PasskeySessions.renew: ended (\(reason.rawValue)); session forgotten")
        store.delete()
        return .sessionEnded(reason)
    }

    /// Only identity's own reasons; the client-side ones never come over the wire.
    private static func serverReason(_ reason: SessionEndReason) -> SessionEndReason? {
        switch reason {
        case .responseLost, .unexpectedResponse: nil
        default: reason
        }
    }

    /// Errors URLSession reports before any byte reaches the server.
    private static func neverSent(_ error: URLError) -> Bool {
        [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
         .callIsActive, .appTransportSecurityRequiresSecureConnection].contains(error.code)
    }

    // MARK: End

    /// Signs the session out and forgets it here, whatever identity answers.
    func end(via endpoint: PasskeySessionEndpoint) async {
        await serialized { await self.performEnd(via: endpoint) }
    }

    private func performEnd(via endpoint: PasskeySessionEndpoint) async {
        guard let record = store.load() else { return }
        await signOut(record, via: endpoint)
    }

    /// Signs `record`'s session out at identity, whatever it answers, and forgets any session kept here.
    private func signOut(_ record: PasskeySessionRecord, via endpoint: PasskeySessionEndpoint) async {
        defer { store.delete() }
        guard let key = try? keys.restore(record.deviceKey),
              let signature = try? key.signature(for: Data(PasskeySessionMessage.signout(sessionId: record.sessionId).utf8))
        else {
            print("PasskeySessions.end: the device key no longer signs; session forgotten")
            return
        }
        var request = Self.post("session/signout", [
            "sessionId": record.sessionId,
            "signature": signature.base64URLEncodedString(),
        ], at: endpoint)
        request.timeoutInterval = Self.shortTimeout
        let status = try? await Self.send(request, via: endpoint).1
        print("PasskeySessions.end: status=\(status.map(String.init) ?? "none"); session forgotten")
    }

    /// Forgets `account`'s session without asking identity: its deletion ends the session there.
    func discard(account: UUID) async {
        await serialized {
            guard let record = self.store.load(), UUID(uuidString: record.account) == account else { return }
            self.store.delete()
        }
    }

    // MARK: Transport

    private static func post(_ path: String, _ body: [String: String], at endpoint: PasskeySessionEndpoint) -> URLRequest {
        var request = URLRequest(url: endpoint.identity.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// The body and status; a non-HTTP answer counts as status 0.
    private static func send(_ request: URLRequest, via endpoint: PasskeySessionEndpoint) async throws -> (Data, Int) {
        let (data, response) = try await endpoint.send(request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// An error without any credential: its type and, for the keychain, its status.
    private static func describe(_ error: Error) -> String {
        if case let KeychainPasskeySessionStore.StoreError.status(status) = error { return "keychain status \(status)" }
        return String(describing: type(of: error))
    }

    private struct OpenReply: Decodable {
        let sessionId: String
        let credential: String
        let idleTimeoutSeconds: Int?
    }

    private struct RefreshReply: Decodable {
        let token: String
        let expiresAt: Int64
        let credential: String
        let sessionExpiresAt: Int64
    }

    private struct Refusal: Decodable {
        let error: String?
        let reason: String?
    }
}

// MARK: - ArkavoClient

public extension ArkavoClient {
    /// Renews this app's passkey session: a fresh auth token without the passkey.
    ///
    /// The sign-in (`connect`) or the registration (`registerAccount`) opened
    /// the session. The next credential is kept
    /// before this returns; no token is written, so the app stores the token
    /// itself (only if the stored token is still the same account's).
    /// Renewals run one at a time per process; concurrent callers share one.
    ///
    /// Renew only while the person is using the app (frontmost with input in
    /// the last 15 min, or a recording, stream, publish or playback running):
    /// before `expiresAt`, and once on a 401 from a resource server. Never on a
    /// background timer, which would keep an idle session alive.
    ///
    /// - Throws: `PasskeySessionError.noSession` or `.sessionEnded`: sign in
    ///   with the passkey. `.serverFailure`: the session is unchanged, renew
    ///   later. A `URLError` for a request that never left the device, or the
    ///   device key's signing error: the session is unchanged.
    func renewSession() async throws -> RenewedSession {
        try await passkeySessions.renew(via: passkeySessionEndpoint)
    }

    /// `renewSession()`, only when this app's passkey session is `account`'s: pass the account the
    /// stored auth token names (`account(ofAuthToken:)`), so a renewed token is never written over
    /// another account's. The shared token can come to name another account through another Arkavo app.
    ///
    /// The token it returns always names `account`: the renewed token's own account is checked too,
    /// since another session operation (a sign-in, a sign-out) can run between the first check and the
    /// renewal.
    ///
    /// - Throws: `PasskeySessionAccountMismatch` when the session is another account's or there is
    ///   none, before any request; or, when the session changed while the renewal waited its turn, after
    ///   it, and its token is dropped. Otherwise as `renewSession()`.
    func renewSession(expecting account: UUID) async throws -> RenewedSession {
        let sessionAccount = await passkeySessions.account()
        guard sessionAccount == account else {
            throw PasskeySessionAccountMismatch(expected: account, sessionAccount: sessionAccount)
        }
        let renewed = try await passkeySessions.renew(via: passkeySessionEndpoint)
        let renewedAccount = CWTSubject.sub(fromToken: renewed.token).flatMap { UUID(uuidString: $0) }
        guard renewedAccount == account else {
            throw PasskeySessionAccountMismatch(expected: account, sessionAccount: renewedAccount)
        }
        return renewed
    }

    /// Signs this app's passkey session out and forgets it on this device,
    /// whatever identity answers. Call it on sign-out and before deleting the
    /// account; `disconnect()` does not. The shared token is left as it is.
    func endSession() async {
        await passkeySessions.end(via: passkeySessionEndpoint)
    }
}

import CryptoKit
import DeviceCheck
import Foundation

/// App Attest as the device-token binding uses it. Tests replace it, so `DCAppAttestService` is never touched.
public protocol DeviceAttesting: Sendable {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data
}

/// `DCAppAttestService.shared`. A device has a limited number of App Attest keys, so only `DeviceTokenProvider` calls
/// `generateKey`, under its cap.
public struct SystemDeviceAttester: DeviceAttesting {
    public init() {}

    public var isSupported: Bool { DCAppAttestService.shared.isSupported }

    public func generateKey() async throws -> String {
        try await DCAppAttestService.shared.generateKey()
    }

    public func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.attestKey(keyID, clientDataHash: clientDataHash)
    }

    public func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        try await DCAppAttestService.shared.generateAssertion(keyID, clientDataHash: clientDataHash)
    }
}

/// A device token for publishing: the identity service's DeviceCheck CWT, minted from an App Attest key bound to the
/// account and sent to the publishing node as `X-Entity-Token`.
///
/// `token(for:minimumFreshness:)` takes the passkey CWT the publish request is about to send. Its `sub` scopes
/// everything: the cache, the stored key, the new-key cap and the mint in flight. A key is bound once per account (`GET
/// challenge`, `generateKey`, `attestKey`, `POST attest`), and each mint trades an assertion for a token (`GET
/// assert-challenge`, `generateAssertion`, `POST assert`). The service keeps one attest and one assert state per
/// session cookie, so mints run one at a time.
///
/// Everything of a mint is one account's: the handle is asked for by the token's `sub`, and a minted token counts only
/// when it names that account (`DeviceTokenClaims.account`).
///
/// Every failure answers nil within `maximumWait`. Nothing is logged of the passkey, a token, a key ID or an assertion.
/// The Keychain (the stored key and the handle) is read and written on a queue of the provider's own, so a stalled
/// `SecItem*` call never holds the actor.
public actor DeviceTokenProvider {
    /// How long a token counts as attested, from the assertion it was minted with.
    public static let attestedLifetime: TimeInterval = 900
    /// What `token(for:minimumFreshness:)` asks for unless told otherwise.
    public static let defaultMinimumFreshness: TimeInterval = 300
    /// At most one new key per `sub` in this interval.
    static let newKeyInterval: TimeInterval = 86_400
    /// How long an account gets no new key once the identity service's key policy turned one down: this device's next
    /// key would fare the same.
    static let policyRejectionInterval: TimeInterval = 30 * 86_400
    static let requestTimeout: TimeInterval = 10
    /// The longest `token(for:minimumFreshness:)` keeps a publish waiting.
    public static let maximumWait: TimeInterval = 15
    /// A mint that gave no token is remembered this long, for the same `sub` only: the requests of one publish then pay
    /// for one failed mint, not one each.
    static let failureWindow: TimeInterval = 60

    /// The storage key of `sub`'s last new key (a `Date`), written before `generateKey`.
    nonisolated func newKeyStorageKey(sub: String) -> String { "\(storageKeyPrefix).newKeyAt.\(sub)" }
    /// The storage key of when the key policy last turned down a key of `sub` (a `Date`).
    nonisolated func policyRejectedStorageKey(sub: String) -> String { "\(storageKeyPrefix).policyRejectedAt.\(sub)" }

    private struct Minted {
        let token: String
        /// When its assertion was made.
        let at: Date
    }

    private struct Mint {
        let id: UUID
        let sub: String
        let minimumFreshness: TimeInterval
        let task: Task<String?, Never>
    }

    /// Who a request to the identity service is for.
    private struct Caller {
        let sub: String
        let handle: String
        let authToken: String
    }

    private enum MintResult {
        case token(Minted)
        case none
        /// No request was sent: the cap allows the account no new key yet.
        case capped
    }

    private enum Assertion {
        case token(Minted)
        /// `DCError.invalidKey`, or a 400 `Device Not Found`: the only two results of a mint that drop a key stored
        /// before it.
        case bindingLost
        case failed
    }

    /// The service's whole body when it has no binding for the key: plain text, compared byte for byte.
    private static let deviceNotFound = Data("Device Not Found".utf8)
    /// The service's whole body when it does not find the account.
    private static let userNotFound = Data("User Not Found".utf8)
    /// How long a bind waits before it asks once more, for a new account.
    static let newAccountRetryDelay: TimeInterval = 1

    private let identityURL: URL
    private let transport: PublishingTransport
    private let attester: any DeviceAttesting
    private let handle: @Sendable (_ sub: String) async -> String?
    private let keys: DeviceKeyStore
    private let storage: any PublishingStorage
    private nonisolated let storageKeyPrefix: String
    private let now: @Sendable () -> Date
    private let wait: @Sendable (TimeInterval) async throws -> Void
    private let log: PublishingLog
    /// A test seam: called once a mint is queued and waiting behind the one before it.
    private let onQueued: (@Sendable () -> Void)?
    /// Where the Keychain calls run: a stalled one blocks this queue's thread, never the actor.
    private let keychainQueue: DispatchQueue
    /// The same queue, for the handle's read.
    private let keychainExecutor: QueueExecutor

    private var minted: [String: Minted] = [:]
    /// When `sub`'s last mint gave no token. A mint that gives one clears it.
    private var failedAt: [String: Date] = [:]
    /// Key IDs whose Keychain save failed, kept for this launch and saved again on the next mint.
    private var unsavedKeys: [String: String] = [:]
    /// When the limits on new keys began, by storage key, as far as this launch set them: a storage that loses one
    /// allows no key more.
    private var limitStarts: [String: Date] = [:]
    /// The last mint started: running, or queued behind the one before it.
    private var inFlight: Mint?

    /// - Parameters:
    ///   - transport: Over one session of its own for all four calls (`makeSession()`): the challenge is held in the
    ///     service's session, by its cookie.
    ///   - handle: The handle of the account `sub`, which names it to the challenge routes; nil when the app doesn't know
    ///     it, for example because another account signed in since. Never another account's. It starts on a queue of the
    ///     provider's own, so it may block.
    ///   - storage: Where the limits on new keys are kept, under `storageKeyPrefix`. They are this device's alone: a
    ///     storage that isn't copied to another device, a backup included (`PublishingStorage`). A limit it doesn't keep
    ///     costs no key: none is made then.
    ///   - wait: Sleeps for this many seconds.
    public init(identityURL: URL, transport: PublishingTransport, attester: any DeviceAttesting,
                handle: @escaping @Sendable (_ sub: String) async -> String?, keys: DeviceKeyStore,
                storage: any PublishingStorage, storageKeyPrefix: String,
                now: @escaping @Sendable () -> Date = { Date() },
                wait: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                log: PublishingLog = .silent) {
        self.init(identityURL: identityURL, transport: transport, attester: attester, handle: handle, keys: keys,
                  storage: storage, storageKeyPrefix: storageKeyPrefix, now: now, wait: wait, log: log, onQueued: nil)
    }

    init(identityURL: URL, transport: PublishingTransport, attester: any DeviceAttesting,
         handle: @escaping @Sendable (_ sub: String) async -> String?, keys: DeviceKeyStore,
         storage: any PublishingStorage, storageKeyPrefix: String,
         now: @escaping @Sendable () -> Date,
         wait: @escaping @Sendable (TimeInterval) async throws -> Void,
         log: PublishingLog,
         onQueued: (@Sendable () -> Void)?) {
        self.identityURL = identityURL
        self.transport = transport
        self.attester = attester
        self.handle = handle
        self.keys = keys
        self.storage = storage
        self.storageKeyPrefix = storageKeyPrefix
        self.now = now
        self.wait = wait
        self.log = log
        self.onQueued = onQueued
        keychainQueue = DispatchQueue(label: "com.arkavo.ArkavoPublishing.deviceToken.keychain")
        keychainExecutor = QueueExecutor(queue: keychainQueue)
    }

    /// A session for the device-check calls: ephemeral, with a cookie jar of its own, which no other call may share. It
    /// refuses TLS below 1.3.
    public static func makeSession() -> URLSession {
        URLSession(configuration: .identityEphemeral)
    }

    /// The device token for the account `authToken` belongs to, or nil. Never throws, and answers within
    /// `maximumWait` of the call: the bound starts first, so the support check, the `sub` read and any wait for the
    /// provider all count. A mint still running then keeps its slot and fills the cache when it finishes.
    ///
    /// Ask again for every request that sends one: before the upload's session, and before the catalog is saved.
    /// - Parameter minimumFreshness: How much longer the token has to count as attested. A cached one with less left is
    ///   minted again. `attestedLifetime` or more takes no cached one: it asks for a token of the mint this call starts,
    ///   or of one for the same account that another such call has under way.
    public nonisolated func token(for authToken: String,
                                  minimumFreshness: TimeInterval = defaultMinimumFreshness) async -> String? {
        let attester = attester
        let log = log
        let minimumFreshness = min(minimumFreshness, Self.attestedLifetime)
        return await Self.bounded(Self.maximumWait, otherwise: nil, wait: wait, log: log) {
            guard attester.isSupported else {
                log("Device token: App Attest is unsupported; going on without one")
                return nil
            }
            guard let sub = CWTSubject.sub(fromToken: authToken), !sub.isEmpty else {
                log("Device token: the session token has no sub; going on without one")
                return nil
            }
            return await self.answer(sub: sub, authToken: authToken, minimumFreshness: minimumFreshness)
        }
    }

    // MARK: - Taking turns

    /// The cached token, or the answer of the mint this caller joins or queues.
    private func answer(sub: String, authToken: String, minimumFreshness: TimeInterval) async -> String? {
        if let token = freshToken(for: sub, minimumFreshness: minimumFreshness) { return token }
        if recentlyFailed(sub) { return nil }
        return await mintTask(for: sub, authToken: authToken, minimumFreshness: minimumFreshness).value
    }

    /// Whether `sub`'s last mint failed less than `failureWindow` ago. Checked after the cache of a good token, and
    /// never on a caller that merely gave up waiting: only a mint's own nil is recorded.
    private func recentlyFailed(_ sub: String) -> Bool {
        guard let failed = failedAt[sub] else { return false }
        guard (0..<Self.failureWindow).contains(now().timeIntervalSince(failed)) else {
            failedAt[sub] = nil
            return false
        }
        log("Device token: the last mint failed moments ago; going on without one")
        return true
    }

    private func freshToken(for sub: String, minimumFreshness: TimeInterval) -> String? {
        guard let entry = minted[sub] else { return nil }
        let age = now().timeIntervalSince(entry.at)
        guard age >= 0, age < Self.attestedLifetime else {
            minted[sub] = nil
            return nil
        }
        return age < Self.attestedLifetime - minimumFreshness ? entry.token : nil
    }

    /// The mint that answers this caller. One for the same `sub` that is at least as fresh is joined. Any other caller
    /// gets a new mint queued behind the last one, so a caller never shares another account's mint.
    private func mintTask(for sub: String, authToken: String, minimumFreshness: TimeInterval) -> Task<String?, Never> {
        let previous = inFlight
        if let running = previous, running.sub == sub, running.minimumFreshness >= minimumFreshness { return running.task }
        let id = UUID()
        let task = Task {
            if previous != nil { self.onQueued?() }
            _ = await previous?.task.value
            return await self.runMint(id: id, sub: sub, authToken: authToken, minimumFreshness: minimumFreshness)
        }
        inFlight = Mint(id: id, sub: sub, minimumFreshness: minimumFreshness, task: task)
        return task
    }

    private func runMint(id: UUID, sub: String, authToken: String, minimumFreshness: TimeInterval) async -> String? {
        defer { if inFlight?.id == id { inFlight = nil } }
        // A mint for this sub may have finished while this one was queued.
        if let token = freshToken(for: sub, minimumFreshness: minimumFreshness) { return token }
        if recentlyFailed(sub) { return nil }
        switch await mint(sub: sub, authToken: authToken) {
        case .token(let new):
            failedAt[sub] = nil
            minted[sub] = new
            return new.token
        case .capped:
            // The cap costs no request, and the window must never hold a rebind past the cap's end.
            return nil
        case .none:
            failedAt[sub] = now()
            return nil
        }
    }

    /// `work`'s answer, or `otherwise` once `limit` passes or the caller is cancelled. `work` runs in a task of its
    /// own, so neither the bound nor a cancelled caller cancels it, and what it starts runs on.
    private static func bounded<Value: Sendable>(
        _ limit: TimeInterval, otherwise: Value, wait: @escaping @Sendable (TimeInterval) async throws -> Void,
        log: PublishingLog, _ work: @escaping @Sendable () async -> Value
    ) async -> Value {
        let answer = FirstAnswer<Value>()
        let timer = Task {
            try? await wait(limit)
            if answer.give(otherwise) { log("Device token: no answer in time; going on without one") }
        }
        Task { answer.give(await work()) }
        let value = await withTaskCancellationHandler {
            await withCheckedContinuation { answer.install($0) }
        } onCancel: {
            answer.give(otherwise)
        }
        timer.cancel()
        return value
    }

    // MARK: - Minting

    private func mint(sub: String, authToken: String) async -> MintResult {
        guard let caller = await caller(sub: sub, authToken: authToken) else { return .none }
        let stored: String?
        do {
            stored = try await storedKey(for: sub)
        } catch {
            log("Device token: the Keychain read failed; no token and no new key")
            return .none
        }
        if let stored {
            switch await redeem(keyID: stored, for: caller) {
            case .token(let token): return .token(token)
            case .failed: return .none
            case .bindingLost:
                log("Device token: the key's binding is lost; dropping it")
                await drop(sub: sub)
            }
        }

        switch await bind(for: caller) {
        case .none: return .none
        case .capped: return .capped
        case .bound(let bound):
            switch await redeem(keyID: bound, for: caller) {
            case .token(let token): return .token(token)
            case .failed: return .none
            case .bindingLost:
                // The service has just confirmed this key's binding and may not see it yet, so the key stays and the
                // next mint's assertion probes it. This also keeps it to one bind per call.
                log("Device token: keeping the key this mint bound; the next assertion probes the binding")
                return .none
            }
        }
    }

    private func caller(sub: String, authToken: String) async -> Caller? {
        let find = handle
        guard let handle = await withTaskExecutorPreference(keychainExecutor, operation: { await find(sub) }),
              !handle.isEmpty else {
            log("Device token: the account has no handle")
            return nil
        }
        return Caller(sub: sub, handle: handle, authToken: authToken)
    }

    /// Whether `sub` may have no new key yet.
    private func isCapped(_ sub: String) -> Bool {
        let waits = [(newKeyStorageKey(sub: sub), Self.newKeyInterval),
                     (policyRejectedStorageKey(sub: sub), Self.policyRejectionInterval)]
        return waits.contains { key, interval in
            guard let start = limitStart(key) else { return false }
            return now() < start.addingTimeInterval(interval)
        }
    }

    /// When the limit under `key` began, by the storage or by this launch, whichever is later; nil when neither has one.
    /// A value that is there and isn't a date counts as a limit that begins now.
    private func limitStart(_ key: String) -> Date? {
        if storage.value(forKey: key) != nil {
            guard let kept = storage.object(forKey: key) as? Date else {
                log("Device token: a limit on new keys is unreadable; it begins now")
                let start = limitStarts[key] ?? now()
                keepLimit(key, start: start)
                return start
            }
            return max(kept, limitStarts[key] ?? kept)
        }
        return limitStarts[key]
    }

    /// Whether the storage has the limit now.
    @discardableResult
    private func keepLimit(_ key: String, start: Date) -> Bool {
        limitStarts[key] = start
        storage.setObject(start, forKey: key)
        guard let kept = storage.object(forKey: key) as? Date else { return false }
        return abs(kept.timeIntervalSince(start)) < 1
    }

    private enum Binding {
        case bound(String)
        case none
        case capped
    }

    /// Binds a new key to an account that has none. Within the cap it does nothing.
    ///
    /// A key that the service's key policy turns down is never bound, so it is noted, and dropped at once.
    ///
    /// The cap timestamp is written, and read back, before `generateKey`, so a crash mid-bind still counts; a storage
    /// that doesn't keep it gets no key. An `attestKey` failure drops the key, which was never stored. Once stored, the
    /// key stays stored whatever `POST attest` answers: a lost reply proves nothing, and the next assertion probes it.
    private func bind(for caller: Caller) async -> Binding {
        guard !isCapped(caller.sub) else {
            log("Device token: the cap allows this account no new key yet")
            return .capped
        }
        // A failure here costs no key.
        guard let challenge = await challenge(at: "device-check/challenge", for: caller, retriesUserNotFound: true) else {
            return .none
        }

        guard keepLimit(newKeyStorageKey(sub: caller.sub), start: now()) else {
            log("Device token: the storage doesn't keep the limit on new keys; no new key")
            return .none
        }
        let keyID: String
        do {
            keyID = try await attester.generateKey()
        } catch {
            log("Device token: generateKey failed")
            return .none
        }
        let attestation: Data
        do {
            attestation = try await attester.attestKey(keyID, clientDataHash: Self.clientDataHash(challenge))
        } catch {
            log("Device token: attestKey failed; the key is dropped")
            return .none
        }
        await save(keyID, sub: caller.sub)

        switch await postAttestation(attestation, of: keyID, challenge: challenge) {
        case .bound:
            return .bound(keyID)
        case .policyRejected:
            log("Device token: the key policy turned the key down; dropping it")
            keepLimit(policyRejectedStorageKey(sub: caller.sub), start: now())
            await drop(sub: caller.sub)
            return .capped
        case .notConfirmed:
            log("Device token: keeping the key; the next assertion probes the binding")
            return .none
        }
    }

    private enum AttestReply {
        case bound
        /// The key doesn't meet the service's policy, and no other challenge changes that.
        case policyRejected
        /// Any other answer, or none.
        case notConfirmed
    }

    /// Whether an answer says that the key doesn't meet the service's policy: 403 with this `error`. Its `message` may
    /// change.
    private static func isPolicyRejection(_ status: Int, _ body: Data) -> Bool {
        struct Body: Decodable { let error: String }
        return status == 403 && (try? JSONDecoder().decode(Body.self, from: body))?.error == "key_policy_rejected"
    }

    private func postAttestation(_ attestation: Data, of keyID: String, challenge: String) async -> AttestReply {
        let request = post("device-check/attest", [
            "key_id": keyID,
            "attestation_object": attestation.base64EncodedString(),
            "client_data_hash": Self.clientDataHash(challenge).base64EncodedString(),
        ])
        guard let (data, response) = await send(request) else { return .notConfirmed }
        if (200..<300).contains(response.statusCode) { return .bound }
        log("Device token: the attestation was refused")
        return Self.isPolicyRejection(response.statusCode, data) ? .policyRejected : .notConfirmed
    }

    /// Trades an assertion with `keyID` for a device token.
    private func redeem(keyID: String, for caller: Caller) async -> Assertion {
        guard let challenge = await challenge(at: "device-check/assert-challenge", for: caller) else { return .failed }
        let clientDataHash = Self.clientDataHash(challenge)
        let assertedAt = now()
        let assertion: Data
        do {
            assertion = try await attester.generateAssertion(keyID, clientDataHash: clientDataHash)
        } catch let error as DCError where error.code == .invalidKey {
            log("Device token: App Attest says the key is invalid")
            return .bindingLost
        } catch {
            log("Device token: generateAssertion failed; keeping the key")
            return .failed
        }

        let request = post("device-check/assert", [
            "key_id": keyID,
            "assertion": assertion.base64EncodedString(),
            "client_data_hash": clientDataHash.base64EncodedString(),
        ])
        guard let (data, response) = await send(request) else { return .failed }
        guard (200..<300).contains(response.statusCode) else {
            // The exact plain-text body: a JSON error field, extra whitespace or another status is some other answer.
            if response.statusCode == 400, data == Self.deviceNotFound {
                log("Device token: the service has no binding for the key")
                return .bindingLost
            }
            log("Device token: the assertion was refused")
            return .failed
        }
        struct Body: Decodable { let token: String }
        guard let token = try? JSONDecoder().decode(Body.self, from: data).token, !token.isEmpty else {
            log("Device token: the assertion's answer has an unusable body")
            return .failed
        }
        // The key stays: a new one is this device's to spend, and wouldn't answer for the account either.
        guard DeviceTokenClaims(token: token).account == caller.sub else {
            log("Device token: the token doesn't name the account it was minted for; it is dropped")
            return .failed
        }
        return .token(Minted(token: token, at: assertedAt))
    }

    // MARK: - Keys

    /// A key a failed save left in memory comes first, and its save is retried; then the Keychain's.
    private func storedKey(for sub: String) async throws -> String? {
        if let unsaved = unsavedKeys[sub] {
            await save(unsaved, sub: sub)
            return unsaved
        }
        let get = keys.get
        return try await offActor { try get(sub) }
    }

    /// A failed save keeps the key in memory for this launch: it never costs another key.
    private func save(_ keyID: String, sub: String) async {
        let save = keys.save
        do {
            try await offActor { try save(keyID, sub) }
            unsavedKeys[sub] = nil
        } catch {
            unsavedKeys[sub] = keyID
            log("Device token: the Keychain save failed; keeping the key in memory")
        }
    }

    private func drop(sub: String) async {
        unsavedKeys[sub] = nil
        let delete = keys.delete
        do {
            try await offActor { try delete(sub) }
        } catch {
            log("Device token: deleting the dropped key failed")
        }
    }

    /// Runs a blocking Keychain call on `keychainQueue` and suspends until it returns, leaving the actor free.
    private nonisolated func offActor<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            keychainQueue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    // MARK: - Requests

    /// `GET <route>/<handle>` with the passkey CWT as `X-Auth-Token`; answers `{"challenge": "<uuid>"}`.
    /// - Parameter retriesUserNotFound: Asks once more, `newAccountRetryDelay` later, when the service answers 400
    ///   with exactly `User Not Found`.
    private func challenge(at route: String, for caller: Caller, retriesUserNotFound: Bool = false) async -> String? {
        var request = URLRequest(url: identityURL.appending(path: route).appending(component: caller.handle))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(caller.authToken, forHTTPHeaderField: "X-Auth-Token")
        guard let (data, response) = await send(request) else { return nil }
        guard response.statusCode == 200 else {
            log("Device token: the challenge was refused")
            guard retriesUserNotFound, response.statusCode == 400, data == Self.userNotFound else { return nil }
            log("Device token: the account wasn't found; asking once more")
            guard (try? await wait(Self.newAccountRetryDelay)) != nil else { return nil }
            return await challenge(at: route, for: caller)
        }
        struct Body: Decodable { let challenge: String }
        guard let challenge = try? JSONDecoder().decode(Body.self, from: data).challenge, !challenge.isEmpty else {
            log("Device token: the challenge has an unusable body")
            return nil
        }
        return challenge
    }

    /// Binary fields are standard padded base64; `key_id` goes exactly as App Attest returned it.
    private func post(_ route: String, _ body: [String: String]) -> URLRequest {
        var request = URLRequest(url: identityURL.appending(path: route))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        return request
    }

    private func send(_ request: URLRequest) async -> (Data, HTTPURLResponse)? {
        var request = request
        request.timeoutInterval = Self.requestTimeout
        do {
            return try await transport.send(request, within: .small)
        } catch {
            log("Device token: the identity service gave no answer")
            return nil
        }
    }

    /// SHA-256 of the challenge string's UTF-8 bytes.
    static func clientDataHash(_ challenge: String) -> Data {
        Data(SHA256.hash(data: Data(challenge.utf8)))
    }
}

/// Runs what a task does outside any actor on `queue`.
private final class QueueExecutor: TaskExecutor {
    private let queue: DispatchQueue

    init(queue: DispatchQueue) { self.queue = queue }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

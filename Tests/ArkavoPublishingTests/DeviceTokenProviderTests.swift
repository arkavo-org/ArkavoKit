import CryptoKit
import DeviceCheck
import Foundation
import XCTest
@testable import ArkavoPublishing

/// Minting a device token for publishing from an App Attest key bound to the account, how fresh a kept token has to be,
/// and the key lifecycle that keeps a device-token failure from blocking a publish or spending a key it needn't.
///
/// Everything runs behind the provider's seams: a fake App Attest service, an in-memory key store, a stub of the
/// identity service's device-check routes, a settable clock and a `wait` the test fires by hand. Nothing here touches
/// `DCAppAttestService` or the real Keychain.
@MainActor
final class DeviceTokenProviderTests: XCTestCase {
    nonisolated private static let subA = "0a1b2c3d-0000-4000-8000-0000000000aa"
    nonisolated private static let subB = "0a1b2c3d-0000-4000-8000-0000000000bb"
    private static let tokenA = TestTokens.token(sub: subA, exp: 4_000_000_000)
    private static let tokenB = TestTokens.token(sub: subB, exp: 4_000_000_000)

    nonisolated private static let keyPrefix = "Test.DeviceToken"
    nonisolated private static func capKey(_ sub: String) -> String { "\(keyPrefix).newKeyAt.\(sub)" }
    nonisolated private static func hash(_ challenge: String) -> Data { Data(SHA256.hash(data: Data(challenge.utf8))) }

    // MARK: - Harness

    private struct Harness {
        let provider: DeviceTokenProvider
        let identity: DeviceCheckStub
        let attester: FakeAttester
        let keys: MemoryKeyStore
        /// The provider's suite, through a second instance: the provider owns the one it was given.
        let defaults: UserDefaults
        let clock: TestClock
        let waits: FakeWait
        /// Counts the callers whose mint is queued behind another turn.
        let queued: Arrivals
        /// The handle read: open unless a test closes it.
        let handleGate: BlockingGate

        func cap(_ sub: String) -> Date? { defaults.object(forKey: DeviceTokenProviderTests.capKey(sub)) as? Date }
        var routes: [DeviceCheckStub.Route] { identity.requests.map(\.route) }
    }

    /// - Parameter handles: Each account's handle, for a test of two; otherwise `handle` for all.
    private func harness(handle: String? = "creator", handles: (@Sendable (_ sub: String) -> String?)? = nil) -> Harness {
        let suiteName = ThrowawayDefaults.suiteName(for: self)
        let identity = DeviceCheckStub()
        let attester = FakeAttester()
        let keys = MemoryKeyStore()
        let clock = TestClock()
        let waits = FakeWait()
        let handleGate = BlockingGate()
        let queued = Arrivals()
        let provider = DeviceTokenProvider(
            identityURL: TestServices.identity, transport: identity.transport, attester: attester,
            handle: { sub in
                handleGate.pass()
                return handles?(sub) ?? handle
            },
            keys: keys.store, storage: .userDefaults(UserDefaults(suiteName: suiteName)!), storageKeyPrefix: Self.keyPrefix,
            now: clock.closure, wait: waits.closure, log: .silent, onQueued: { queued.record() })
        return Harness(provider: provider, identity: identity, attester: attester, keys: keys,
                       defaults: UserDefaults(suiteName: suiteName)!, clock: clock, waits: waits,
                       queued: queued, handleGate: handleGate)
    }

    /// `token(for:)`, awaited under a deadline so a regression fails the test instead of hanging the suite.
    private func mint(_ h: Harness, _ authToken: String) async -> String? {
        let provider = h.provider
        return await value(of: Task { await provider.token(for: authToken) })
    }

    /// `token(for:minimumFreshness:)` for account A, under the same deadline.
    private func mint(_ h: Harness, freshFor minimumFreshness: TimeInterval) async -> String? {
        await value(of: ask(h, freshFor: minimumFreshness))
    }

    /// A call for account A that asks for `minimumFreshness`, not awaited.
    private func ask(_ h: Harness, freshFor minimumFreshness: TimeInterval) -> Task<String?, Never> {
        let provider = h.provider
        let token = Self.tokenA
        return Task { await provider.token(for: token, minimumFreshness: minimumFreshness) }
    }

    private func value(of task: Task<String?, Never>) async -> String? {
        let answered = expectation(description: "token(for:) answered")
        let box = Box<String?>(nil)
        Task {
            box.set(await task.value)
            answered.fulfill()
        }
        await fulfillment(of: [answered], timeout: 5)
        return Self.name(box.get())
    }

    /// The readable name the stub gave a token.
    nonisolated private static func name(_ token: String?) -> String? {
        token.map { CWTSubject.textClaim("name", fromToken: $0) ?? $0 }
    }

    /// Returns once `arrivals` has counted `count`, or fails after a deadline that a passing run never reaches.
    private func reach(_ arrivals: Arrivals, _ count: Int) async {
        let reached = expectation(description: "\(count) arrival(s)")
        arrivals.notify(at: count) { reached.fulfill() }
        await fulfillment(of: [reached], timeout: 5)
    }

    // MARK: - Support

    func testUnsupportedSendsNothing() async {
        let h = harness()
        h.attester.setSupported(false)
        h.keys.set("key-9", for: Self.subA)

        let token = await mint(h, Self.tokenA)

        XCTAssertNil(token)
        XCTAssertTrue(h.identity.requests.isEmpty)
        XCTAssertTrue(h.attester.calls.isEmpty)
        XCTAssertTrue(h.keys.ops.isEmpty)
    }

    func testStalledSupportCheckReturnsNilWithinTheBound() async {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        let supportGate = h.attester.supportGate
        supportGate.close()
        addTeardownBlock { supportGate.open() }
        let provider = h.provider
        let token = Self.tokenA

        // The support check blocks its thread, as a stalled system call would.
        let first = Task { await provider.token(for: token) }
        await reach(supportGate.arrivals, 1)
        await reach(h.waits.arrivals, 1)
        XCTAssertEqual(h.waits.durations, [15])
        h.waits.fire(0)
        let timedOut = await value(of: first)
        XCTAssertNil(timedOut)

        // Released as unsupported, the work that was left sends nothing and spends no key.
        h.attester.setSupported(false)
        supportGate.open()
        let unsupported = await mint(h, token)
        XCTAssertNil(unsupported)
        XCTAssertTrue(h.identity.requests.isEmpty)
        XCTAssertTrue(h.attester.calls.isEmpty)
        XCTAssertTrue(h.keys.ops.isEmpty)
    }

    func testNoHandleOrSubSendsNothing() async {
        let noHandle = harness(handle: nil)
        noHandle.keys.set("key-9", for: Self.subA)
        let withoutHandle = await mint(noHandle, Self.tokenA)
        XCTAssertNil(withoutHandle)
        XCTAssertTrue(noHandle.identity.requests.isEmpty)
        XCTAssertTrue(noHandle.attester.calls.isEmpty)

        let h = harness()
        let notACWT = await mint(h, "not-a-cwt")
        let emptySub = await mint(h, TestTokens.token(sub: "", exp: 4_000_000_000))
        XCTAssertNil(notACWT)
        XCTAssertNil(emptySub)
        XCTAssertTrue(h.identity.requests.isEmpty)
        XCTAssertTrue(h.attester.calls.isEmpty)
        XCTAssertTrue(h.keys.ops.isEmpty)
    }

    /// The service holds a challenge in the session a cookie names, so no other call may share this one's jar.
    func testItsSessionHasACookieJarOfItsOwn() {
        let configuration = DeviceTokenProvider.makeSession().configuration
        let another = DeviceTokenProvider.makeSession().configuration
        XCTAssertNotNil(configuration.httpCookieStorage)
        XCTAssertTrue(configuration.httpCookieStorage !== another.httpCookieStorage)
        XCTAssertTrue(configuration.httpCookieStorage !== HTTPCookieStorage.shared)
        XCTAssertTrue(configuration.urlCache == nil || configuration.urlCache !== URLCache.shared)
        XCTAssertEqual(configuration.tlsMinimumSupportedProtocolVersion, .TLSv13)
    }

    /// The challenge route takes the session token, which must reach no other host.
    func testARedirectedChallengeGivesNoTokenAndIsNotFollowed() async throws {
        let (session, host) = RedirectingStub.session(status: 307)
        defer { session.invalidateAndCancel() }
        let keys = MemoryKeyStore()
        keys.set("key-9", for: Self.subA)
        let attester = FakeAttester()
        let provider = DeviceTokenProvider(
            identityURL: try XCTUnwrap(URL(string: "https://\(host)")), transport: publishingTransport(over: session),
            attester: attester, handle: { _ in "creator" }, keys: keys.store,
            storage: .userDefaults(UserDefaults(suiteName: ThrowawayDefaults.suiteName(for: self))!),
            storageKeyPrefix: Self.keyPrefix)
        let token = await provider.token(for: Self.tokenA)
        XCTAssertNil(token)
        XCTAssertEqual(RedirectingStub.requested(host: host), ["/device-check/assert-challenge/creator"])
        XCTAssertTrue(attester.calls.isEmpty)
    }

    /// The two limits on new keys go to the storage the provider was given, and nothing else does.
    func testOnlyTheLimitsOnNewKeysAreStored() async throws {
        let (storage, identity, clock) = (MemoryStorage(), DeviceCheckStub(), TestClock())
        func provider(_ keys: MemoryKeyStore) -> DeviceTokenProvider {
            DeviceTokenProvider(identityURL: TestServices.identity, transport: identity.transport, attester: FakeAttester(),
                                handle: { _ in "creator" }, keys: keys.store, storage: storage,
                                storageKeyPrefix: Self.keyPrefix, now: clock.closure)
        }
        let first = await provider(MemoryKeyStore()).token(for: Self.tokenA)
        XCTAssertNotNil(first)
        XCTAssertEqual(storage.keys, [Self.capKey(Self.subA)])
        XCTAssertEqual(storage.object(forKey: Self.capKey(Self.subA)) as? Date, clock.closure())

        // Another provider with no key of the account, over the same storage: the limit holds.
        let second = await provider(MemoryKeyStore()).token(for: Self.tokenA)
        XCTAssertNil(second)
    }

    /// Keeps what it is given only for the keys `keeps` allows.
    private struct ForgetfulStorage: PublishingStorage {
        let kept = MemoryStorage()
        let keeps: @Sendable (String) -> Bool
        func value(forKey key: String) -> Data? { kept.value(forKey: key) }
        func setValue(_ value: Data?, forKey key: String) { if keeps(key) { kept.setValue(value, forKey: key) } }
    }

    private func provider(_ storage: any PublishingStorage, keys: MemoryKeyStore = MemoryKeyStore(),
                          attester: FakeAttester, identity: DeviceCheckStub, clock: TestClock) -> DeviceTokenProvider {
        DeviceTokenProvider(identityURL: TestServices.identity, transport: identity.transport, attester: attester,
                            handle: { _ in "creator" }, keys: keys.store, storage: storage,
                            storageKeyPrefix: Self.keyPrefix, now: clock.closure)
    }

    /// A device has only so many App Attest keys: without a limit that is kept, there is no new key.
    func testAStorageThatDoesntKeepTheLimitGetsNoKey() async {
        let (identity, attester, clock) = (DeviceCheckStub(), FakeAttester(), TestClock())
        let provider = provider(ForgetfulStorage { _ in false }, attester: attester, identity: identity, clock: clock)
        for _ in 0..<2 {
            let token = await provider.token(for: Self.tokenA)
            XCTAssertNil(token)
            clock.advance(61)
        }
        XCTAssertEqual(attester.generateKeyCount, 0)
    }

    /// The limit of a turned-down key holds for the launch when the storage doesn't keep it.
    func testALimitThatIsntKeptHoldsForThisLaunch() async {
        let (identity, attester, clock) = (DeviceCheckStub(), FakeAttester(), TestClock())
        identity.reply(.attest, .status(403, #"{"error":"key_policy_rejected","message":"no"}"#))
        let storage = ForgetfulStorage { $0 == Self.capKey(Self.subA) }
        let provider = provider(storage, attester: attester, identity: identity, clock: clock)
        let refused = await provider.token(for: Self.tokenA)
        XCTAssertNil(refused)
        XCTAssertEqual(attester.generateKeyCount, 1)
        clock.advance(2 * 86_400)
        let still = await provider.token(for: Self.tokenA)
        XCTAssertNil(still)
        XCTAssertEqual(attester.generateKeyCount, 1)
    }

    func testAnUnreadableLimitBeginsNow() async {
        for unreadable in [Data("not a property list".utf8),
                           try! PropertyListSerialization.data(fromPropertyList: "today", format: .binary, options: 0)] {
            let (identity, attester, clock) = (DeviceCheckStub(), FakeAttester(), TestClock())
            let storage = MemoryStorage()
            storage.setValue(unreadable, forKey: Self.capKey(Self.subA))
            let provider = provider(storage, attester: attester, identity: identity, clock: clock)
            let first = await provider.token(for: Self.tokenA)
            XCTAssertNil(first)
            XCTAssertEqual(storage.object(forKey: Self.capKey(Self.subA)) as? Date, clock.closure())
            clock.advance(86_399)
            let capped = await provider.token(for: Self.tokenA)
            XCTAssertNil(capped)
            XCTAssertEqual(attester.generateKeyCount, 0)
            clock.advance(2)
            let allowed = await provider.token(for: Self.tokenA)
            XCTAssertNotNil(allowed)
            XCTAssertEqual(attester.generateKeyCount, 1)
        }
    }

    // MARK: - One account

    /// The signed-in account can change while a mint waits its turn, so the handle is asked for by account.
    func testAMintIsOneAccountsWhoeverIsSignedInNow() async {
        let h = harness(handles: { $0 == Self.subA ? "creator-a" : "creator-b" })
        let forA = await mint(h, Self.tokenA)
        let forB = await mint(h, Self.tokenB)
        XCTAssertEqual(forA, "device-token-key-1-1")
        XCTAssertEqual(forB, "device-token-key-2-2")
        XCTAssertEqual(h.identity.requests.filter { $0.authToken != nil }.map { "\($0.path) \($0.authToken == Self.tokenA)" }, [
            "/device-check/challenge/creator-a true", "/device-check/assert-challenge/creator-a true",
            "/device-check/challenge/creator-b false", "/device-check/assert-challenge/creator-b false",
        ])
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-1")
        XCTAssertEqual(h.keys.key(for: Self.subB), "key-2")

        // An account whose handle the app doesn't know: its session token goes nowhere.
        let unknown = harness(handle: nil, handles: { $0 == Self.subB ? "creator-b" : nil })
        let none = await mint(unknown, Self.tokenA)
        XCTAssertNil(none)
        XCTAssertTrue(unknown.identity.requests.isEmpty)
    }

    /// A token that names another account, or none, is no token of this one: it isn't given, and isn't kept.
    func testATokenOfAnotherAccountIsNotKept() async {
        for (reason, wrong) in [("another account", Self.subB), ("no account", "")] {
            let h = harness()
            h.keys.set("key-9", for: Self.subA)
            h.identity.bind("key-9", to: wrong)
            let refused = await mint(h, Self.tokenA)
            XCTAssertNil(refused, reason)
            XCTAssertEqual(h.routes, [.assertChallenge, .assert], reason)

            h.identity.bind("key-9", to: Self.subA)
            h.clock.advance(61)
            let minted = await mint(h, Self.tokenA)
            XCTAssertEqual(minted, "device-token-key-9-2", reason)
            XCTAssertEqual(h.keys.key(for: Self.subA), "key-9", "\(reason): the key stays")
            XCTAssertEqual(h.attester.generateKeyCount, 0, "\(reason): and costs no other")
        }
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        h.identity.reply(.assert, .status(200, #"{"token":"not a CWT"}"#))
        let refused = await mint(h, Self.tokenA)
        XCTAssertNil(refused)
    }

    // MARK: - Bind and assert

    func testFirstMintBindsThenAsserts() async {
        let h = harness()
        let capAtKeyGeneration = Box<[Date?]>([])
        nonisolated(unsafe) let defaults = h.defaults
        let capKey = Self.capKey(Self.subA)
        h.attester.onGenerateKey { capAtKeyGeneration.mutate { $0.append(defaults.object(forKey: capKey) as? Date) } }

        let token = await mint(h, Self.tokenA)

        XCTAssertEqual(token, "device-token-key-1-1")
        let requests = h.identity.requests
        XCTAssertEqual(requests.map(\.route), [.challenge, .attest, .assertChallenge, .assert])
        XCTAssertEqual(requests.map(\.method), ["GET", "POST", "GET", "POST"])
        XCTAssertEqual(requests.map(\.path), [
            "/device-check/challenge/creator", "/device-check/attest",
            "/device-check/assert-challenge/creator", "/device-check/assert",
        ])
        XCTAssertEqual(requests[0].authToken, Self.tokenA)
        XCTAssertEqual(requests[2].authToken, Self.tokenA)
        XCTAssertEqual(requests[0].cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(requests[2].cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(requests[1].contentType, "application/json")
        XCTAssertEqual(requests[3].contentType, "application/json")

        // Binary fields are standard padded base64: the fake attestation encodes to "++//AQ==".
        let attestHash = Self.hash("attest-challenge-1")
        XCTAssertEqual(requests[1].json, [
            "key_id": "key-1",
            "attestation_object": "++//AQ==",
            "client_data_hash": attestHash.base64EncodedString(),
        ])
        let assertHash = Self.hash("assert-challenge-1")
        XCTAssertEqual(requests[3].json, [
            "key_id": "key-1",
            "assertion": FakeAttester.assertion(1).base64EncodedString(),
            "client_data_hash": assertHash.base64EncodedString(),
        ])
        XCTAssertEqual(FakeAttester.assertion(1).base64EncodedString(), "///+AQ==")
        // Sent as App Attest's bytes encode, with no `\/` escapes.
        XCTAssertTrue(requests[1].body.contains(#""attestation_object":"++//AQ==""#), requests[1].body)
        XCTAssertTrue(requests[3].body.contains(#""assertion":"///+AQ==""#), requests[3].body)
        XCTAssertEqual(h.attester.calls, [
            .generateKey, .attestKey("key-1", attestHash), .generateAssertion("key-1", assertHash),
        ])

        XCTAssertEqual(h.keys.key(for: Self.subA), "key-1")
        XCTAssertEqual(h.cap(Self.subA), h.clock.now)
        // The cap is written BEFORE generateKey, so a crash mid-bind still counts.
        XCTAssertEqual(capAtKeyGeneration.get(), [h.clock.now])
    }

    func testStoredKeyOnlyAsserts() async {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)

        let token = await mint(h, Self.tokenA)

        XCTAssertEqual(token, "device-token-key-9-1")
        XCTAssertEqual(h.routes, [.assertChallenge, .assert])
        XCTAssertEqual(h.identity.requests[1].json["key_id"], "key-9")
        XCTAssertEqual(h.attester.calls, [.generateAssertion("key-9", Self.hash("assert-challenge-1"))])
        XCTAssertFalse(h.keys.ops.contains { if case .save = $0 { true } else { false } })
        XCTAssertNil(h.cap(Self.subA))
    }

    func testReusesWithinWindowAndRemintsAfter() async {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        let first = await mint(h, Self.tokenA)
        XCTAssertEqual(first, "device-token-key-9-1")

        h.clock.advance(599)
        let reused = await mint(h, Self.tokenA)
        XCTAssertEqual(reused, first)
        XCTAssertEqual(h.routes, [.assertChallenge, .assert])

        h.clock.advance(2)
        let reminted = await mint(h, Self.tokenA)
        XCTAssertEqual(reminted, "device-token-key-9-2")
        XCTAssertEqual(h.routes, [.assertChallenge, .assert, .assertChallenge, .assert])
        XCTAssertEqual(h.attester.generateKeyCount, 0)
    }

    // MARK: - Freshness

    func testAKeptTokenIsReusedOnlyWhileItHasTheAskedFreshnessLeft() async {
        for freshness: TimeInterval in [0, 60, 300, 600, 899] {
            let h = harness()
            h.keys.set("key-9", for: Self.subA)
            let first = await mint(h, freshFor: freshness)
            XCTAssertEqual(first, "device-token-key-9-1", "\(freshness)")

            // A second before the token has less than `freshness` left of its 900 s.
            h.clock.advance(900 - freshness - 1)
            let reused = await mint(h, freshFor: freshness)
            XCTAssertEqual(reused, first, "\(freshness)")
            XCTAssertEqual(h.routes, [.assertChallenge, .assert], "\(freshness)")

            h.clock.advance(1)
            let reminted = await mint(h, freshFor: freshness)
            XCTAssertEqual(reminted, "device-token-key-9-2", "\(freshness)")
            XCTAssertEqual(h.routes, [.assertChallenge, .assert, .assertChallenge, .assert], "\(freshness)")
        }
    }

    func testACallerThatNamesNoFreshnessAsksForFiveMinutes() async {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        let first = await mint(h, Self.tokenA)

        h.clock.advance(599)
        let reused = await mint(h, Self.tokenA)
        XCTAssertEqual(reused, first)

        // 300 s left: enough for a caller that asks for less, and no longer for one that names nothing.
        h.clock.advance(1)
        let enough = await mint(h, freshFor: 299)
        XCTAssertEqual(enough, first)
        XCTAssertEqual(h.attester.assertionCount, 1)
        let reminted = await mint(h, Self.tokenA)
        XCTAssertEqual(reminted, "device-token-key-9-2")
    }

    /// No kept token has that long left, so each call mints; what it mints is still an answer, and is kept for others.
    func testAFreshnessOfTheWholeLifetimeOrMoreAlwaysMints() async {
        for freshness: TimeInterval in [900, 901, 86_400] {
            let h = harness()
            h.keys.set("key-9", for: Self.subA)
            let first = await mint(h, freshFor: freshness)
            let second = await mint(h, freshFor: freshness)
            XCTAssertEqual(first, "device-token-key-9-1", "\(freshness)")
            XCTAssertEqual(second, "device-token-key-9-2", "\(freshness)")

            let kept = await mint(h, Self.tokenA)
            XCTAssertEqual(kept, second, "\(freshness)")
            XCTAssertEqual(h.attester.assertionCount, 2, "\(freshness)")
            XCTAssertEqual(h.attester.generateKeyCount, 0, "\(freshness)")
        }
    }

    func testATokensAgeIsCountedFromJustBeforeItsAssertion() async {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        h.attester.assertionGate.close()
        let first = ask(h, freshFor: 300)
        await reach(h.attester.assertionGate.arrivals, 1)
        // The assertion takes 200 s, and they count.
        h.clock.advance(200)
        h.attester.assertionGate.open()
        let minted = await value(of: first)
        XCTAssertEqual(minted, "device-token-key-9-1")

        h.clock.advance(399)
        let reused = await mint(h, freshFor: 300)
        XCTAssertEqual(reused, minted)
        h.clock.advance(1)
        let reminted = await mint(h, freshFor: 300)
        XCTAssertEqual(reminted, "device-token-key-9-2")
    }

    /// Account A keeps a token with exactly 300 s left, too little for a caller that asks for 300 s or more. One that
    /// asks for `freshness` is minting: its assertion is held at the closed gate.
    private func midMint(freshFor freshness: TimeInterval) async -> (Harness, Task<String?, Never>) {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        let kept = await mint(h, Self.tokenA)
        XCTAssertEqual(kept, "device-token-key-9-1")
        h.clock.advance(600)
        h.attester.assertionGate.close()
        let first = ask(h, freshFor: freshness)
        await reach(h.attester.assertionGate.arrivals, 2)
        return (h, first)
    }

    func testACallerJoinsARunningMintAskedToBeAtLeastAsFresh() async {
        for (running, asked): (TimeInterval, TimeInterval) in [(900, 900), (900, 1000), (900, 400), (300, 300)] {
            let label = "\(running) then \(asked)"
            let (h, first) = await midMint(freshFor: running)
            let reads = h.clock.reads.recorded
            let second = ask(h, freshFor: asked)
            // It has looked at the kept token's age, and joins or queues before the provider does anything else.
            await reach(h.clock.reads, reads + 1)
            h.attester.assertionGate.open()

            let one = await value(of: first)
            let two = await value(of: second)
            XCTAssertEqual(one, "device-token-key-9-2", label)
            XCTAssertEqual(two, one, label)
            XCTAssertEqual(h.queued.recorded, 0, label)
            XCTAssertEqual(h.attester.assertionCount, 2, label)
        }
    }

    func testACallerThatNeedsMoreFreshnessThanTheRunningMintQueuesItsOwn() async {
        let (h, first) = await midMint(freshFor: 300)
        let second = ask(h, freshFor: 900)
        await reach(h.queued, 1)
        XCTAssertEqual(h.attester.assertionCallCount, 2, "one mint at a time")
        h.attester.assertionGate.open()

        let one = await value(of: first)
        let two = await value(of: second)
        XCTAssertEqual(one, "device-token-key-9-2")
        XCTAssertEqual(two, "device-token-key-9-3")
        XCTAssertEqual(h.attester.assertionCount, 3)
    }

    func testAQueuedCallerTakesTheTokenBeforeItOnlyWhenThatIsFreshEnough() async {
        let cases: [(took: TimeInterval, token: String, assertions: Int)] = [
            (0, "device-token-key-9-2", 2), (299, "device-token-key-9-2", 2), (300, "device-token-key-9-3", 3),
        ]
        for (took, token, assertions) in cases {
            let (h, first) = await midMint(freshFor: 300)
            // It needs 600 s, so the mint before it answers it too while that token is younger than 300 s.
            let second = ask(h, freshFor: 600)
            await reach(h.queued, 1)
            h.clock.advance(took)
            h.attester.assertionGate.open()

            let one = await value(of: first)
            let two = await value(of: second)
            XCTAssertEqual(one, "device-token-key-9-2", "\(took)")
            XCTAssertEqual(two, token, "\(took)")
            XCTAssertEqual(h.attester.assertionCount, assertions, "\(took)")
        }
    }

    // MARK: - Account scope

    func testTokenIsScopedToTheRequestsAccount() async {
        let h = harness()
        h.keys.set("key-a", for: Self.subA)

        let forA = await mint(h, Self.tokenA)
        let forB = await mint(h, Self.tokenB)

        XCTAssertEqual(forA, "device-token-key-a-1")
        XCTAssertEqual(forB, "device-token-key-1-2")
        let requests = h.identity.requests
        XCTAssertEqual(requests.map(\.route), [.assertChallenge, .assert, .challenge, .attest, .assertChallenge, .assert])
        XCTAssertEqual(requests.map(\.authToken), [Self.tokenA, nil, Self.tokenB, nil, Self.tokenB, nil])
        XCTAssertEqual(requests[1].json["key_id"], "key-a")
        XCTAssertEqual(requests[3].json["key_id"], "key-1")
        XCTAssertEqual(requests[5].json["key_id"], "key-1")
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-a")
        XCTAssertEqual(h.keys.key(for: Self.subB), "key-1")
        XCTAssertNil(h.cap(Self.subA))
        XCTAssertEqual(h.cap(Self.subB), h.clock.now)

        // A's cached token is still A's alone.
        let forAAgain = await mint(h, Self.tokenA)
        XCTAssertEqual(forAAgain, forA)
        XCTAssertEqual(h.identity.requests.count, 6)
    }

    func testAnotherAccountWaitsForARunningMint() async {
        let h = harness()
        h.keys.set("key-a", for: Self.subA)
        h.keys.set("key-b", for: Self.subB)
        h.attester.assertionGate.close()
        let provider = h.provider
        let (tokenA, tokenB) = (Self.tokenA, Self.tokenB)

        let a = Task { await provider.token(for: tokenA) }
        await reach(h.attester.assertionGate.arrivals, 1)
        let b = Task { await provider.token(for: tokenB) }
        // B's mint is queued behind A's: it has entered the provider and is waiting for A.
        await reach(h.queued, 1)

        // A is mid-assert, yet B has sent nothing.
        XCTAssertEqual(h.routes, [.assertChallenge])
        XCTAssertEqual(h.attester.calls, [.generateAssertion("key-a", Self.hash("assert-challenge-1"))])

        h.attester.assertionGate.open()
        let forA = await value(of: a)
        let forB = await value(of: b)

        XCTAssertEqual(forA, "device-token-key-a-1")
        XCTAssertEqual(forB, "device-token-key-b-2")
        let requests = h.identity.requests
        XCTAssertEqual(requests.map(\.route), [.assertChallenge, .assert, .assertChallenge, .assert])
        XCTAssertEqual(requests.map(\.authToken), [tokenA, nil, tokenB, nil])
        XCTAssertEqual(requests.map { $0.json["key_id"] }, [nil, "key-a", nil, "key-b"])
        XCTAssertEqual(h.queued.recorded, 1)
    }

    func testConcurrentCallsShareOneMint() async {
        let h = harness()
        let challenge = h.identity.gate(.challenge)
        challenge.close()
        let provider = h.provider
        let token = Self.tokenA

        async let first = provider.token(for: token)
        async let second = provider.token(for: token)
        await reach(h.waits.arrivals, 2)
        challenge.open()
        let (one, two) = await (first, second)

        XCTAssertEqual(Self.name(one), "device-token-key-1-1")
        XCTAssertEqual(two, one)
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.attester.assertionCount, 1)
        XCTAssertEqual(h.routes, [.challenge, .attest, .assertChallenge, .assert])
    }

    // MARK: - Rebinding

    func testDeviceNotFoundRebinds() async {
        let h = harness()
        h.keys.set("key-old", for: Self.subA)
        h.identity.reply(.assert, .status(400, "Device Not Found"))
        let keys = h.keys
        let sub = Self.subA
        let storedAtKeyGeneration = Box<[String?]>([])
        h.attester.onGenerateKey { storedAtKeyGeneration.mutate { $0.append(keys.key(for: sub)) } }

        let token = await mint(h, Self.tokenA)

        XCTAssertEqual(token, "device-token-key-1-2")
        let requests = h.identity.requests
        XCTAssertEqual(requests.map(\.route), [.assertChallenge, .assert, .challenge, .attest, .assertChallenge, .assert])
        XCTAssertEqual(requests[1].json["key_id"], "key-old")
        XCTAssertEqual(requests[3].json["key_id"], "key-1")
        XCTAssertEqual(requests[5].json["key_id"], "key-1")
        // The dropped key is deleted before the new one is generated.
        XCTAssertEqual(storedAtKeyGeneration.get(), [nil])
        XCTAssertEqual(h.keys.ops, [.get(Self.subA), .delete(Self.subA), .save("key-1", Self.subA)])
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-1")
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.cap(Self.subA), h.clock.now)
    }

    func testFailedDeleteStillRebinds() async {
        let h = harness()
        h.keys.set("key-old", for: Self.subA)
        h.identity.reply(.assert, .status(400, "Device Not Found"))
        h.keys.failNextDelete(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)))

        let token = await mint(h, Self.tokenA)

        // The delete failure is only logged: the rebind goes on, and the save overwrites the old item.
        XCTAssertEqual(token, "device-token-key-1-2")
        XCTAssertEqual(h.keys.ops, [.get(Self.subA), .delete(Self.subA), .save("key-1", Self.subA)])
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-1")
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.routes, [.assertChallenge, .assert, .challenge, .attest, .assertChallenge, .assert])
    }

    func testInvalidKeyRebinds() async {
        let h = harness()
        h.keys.set("key-old", for: Self.subA)
        h.attester.failNextAssertion(DCError(.invalidKey))

        let token = await mint(h, Self.tokenA)

        XCTAssertEqual(token, "device-token-key-1-1")
        XCTAssertEqual(h.routes, [.assertChallenge, .challenge, .attest, .assertChallenge, .assert])
        XCTAssertEqual(h.attester.calls, [
            .generateAssertion("key-old", Self.hash("assert-challenge-1")),
            .generateKey,
            .attestKey("key-1", Self.hash("attest-challenge-1")),
            .generateAssertion("key-1", Self.hash("assert-challenge-2")),
        ])
        XCTAssertEqual(h.keys.ops, [.get(Self.subA), .delete(Self.subA), .save("key-1", Self.subA)])
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-1")
    }

    func testBindingLostInTheMintThatBoundKeepsTheKey() async {
        let cases: [(String, String?, [DeviceCheckStub.Route], [MemoryKeyStore.Op], String, (Harness) -> Void)] = [
            // A key the service has just confirmed stays, whatever the first assertion with it meets.
            ("Device Not Found", nil, [.challenge, .attest, .assertChallenge, .assert],
             [.get(Self.subA), .save("key-1", Self.subA)], "device-token-key-1-2", {
                $0.identity.reply(.assert, .status(400, "Device Not Found"))
            }),
            ("invalidKey", nil, [.challenge, .attest, .assertChallenge],
             [.get(Self.subA), .save("key-1", Self.subA)], "device-token-key-1-1", {
                $0.attester.failNextAssertion(DCError(.invalidKey))
            }),
            // A rebind is a bind too: the old key goes, the one it just bound stays.
            ("Device Not Found after a rebind", "key-old",
             [.assertChallenge, .assert, .challenge, .attest, .assertChallenge, .assert],
             [.get(Self.subA), .delete(Self.subA), .save("key-1", Self.subA)], "device-token-key-1-3", {
                $0.identity.reply(.assert, .status(400, "Device Not Found"), .status(400, "Device Not Found"))
            }),
        ]

        for (label, stored, routes, ops, probedToken, arrange) in cases {
            let h = harness()
            if let stored { h.keys.set(stored, for: Self.subA) }
            arrange(h)

            let unbound = await mint(h, Self.tokenA)
            XCTAssertNil(unbound, label)
            XCTAssertEqual(h.routes, routes, label)
            XCTAssertEqual(h.keys.key(for: Self.subA), "key-1", label)
            XCTAssertEqual(h.keys.ops, ops, label)
            XCTAssertEqual(h.attester.generateKeyCount, 1, label)

            // The next mint's assertion probes the binding with that same key, once the failure window has passed.
            h.clock.advance(DeviceTokenProvider.failureWindow + 1)
            let probed = await mint(h, Self.tokenA)
            XCTAssertEqual(probed, probedToken, label)
            XCTAssertEqual(h.routes, routes + [.assertChallenge, .assert], label)
            XCTAssertEqual(h.identity.requests.last?.json["key_id"], "key-1", label)
            XCTAssertEqual(h.keys.key(for: Self.subA), "key-1", label)
            XCTAssertEqual(h.keys.ops, ops + [.get(Self.subA)], label)
            XCTAssertEqual(h.attester.generateKeyCount, 1, label)
        }
    }

    func testOtherAssertFailuresKeepTheKey() async {
        let assertOnly: [DeviceCheckStub.Route] = [.assertChallenge, .assert, .assertChallenge, .assert]
        let challengeOnly: [DeviceCheckStub.Route] = [.assertChallenge, .assertChallenge]
        let cases: [(String, [DeviceCheckStub.Route], (Harness) -> Void)] = [
            ("invalid assertion", assertOnly, {
                $0.identity.reply(.assert, .status(400, "Invalid assertion"),
                                  .status(400, "Invalid assertion"))
            }),
            ("invalid counter", assertOnly, {
                $0.identity.reply(.assert, .status(400, "Invalid counter"),
                                  .status(400, "Invalid counter"))
            }),
            // Only the exact plain-text body under a 400 says the binding is lost.
            ("Device Not Found as JSON", assertOnly, {
                $0.identity.reply(.assert, .status(400, #"{"error":"Device Not Found"}"#),
                                  .status(400, #"{"error":"Device Not Found"}"#))
            }),
            ("Device Not Found and a newline", assertOnly, {
                $0.identity.reply(.assert, .status(400, "Device Not Found\n"), .status(400, "Device Not Found\n"))
            }),
            ("a space and Device Not Found", assertOnly, {
                $0.identity.reply(.assert, .status(400, " Device Not Found"), .status(400, " Device Not Found"))
            }),
            ("404 Device Not Found", assertOnly, {
                $0.identity.reply(.assert, .status(404, "Device Not Found"), .status(404, "Device Not Found"))
            }),
            ("no challenge", assertOnly, {
                $0.identity.reply(.assert, .status(400, "No challenge"), .status(400, "No challenge"))
            }),
            ("401", assertOnly, {
                $0.identity.reply(.assert, .status(401, "Unauthorized"), .status(401, "Unauthorized"))
            }),
            ("409", assertOnly, {
                $0.identity.reply(.assert, .status(409, "Conflict"),
                                  .status(409, "Conflict"))
            }),
            ("503", assertOnly, {
                $0.identity.reply(.assert, .status(503, "Unavailable"),
                                  .status(503, "Unavailable"))
            }),
            ("timeout", assertOnly, { $0.identity.reply(.assert, .timeout, .timeout) }),
            ("unusable 200", assertOnly, { $0.identity.reply(.assert, .status(200, "{}"), .status(200, "{}")) }),
            ("assert-challenge 400", challengeOnly, {
                $0.identity.reply(.assertChallenge, .status(400, "User Not Found"), .status(400, "User Not Found"))
            }),
            ("assert-challenge 503", challengeOnly, {
                $0.identity.reply(.assertChallenge, .status(503, "Unavailable"), .status(503, "Unavailable"))
            }),
            ("generateAssertion error", challengeOnly, {
                $0.attester.failNextAssertion(DCError(.serverUnavailable))
                $0.attester.failNextAssertion(DCError(.serverUnavailable))
            }),
        ]

        for (label, routes, arrange) in cases {
            let h = harness()
            h.keys.set("key-9", for: Self.subA)
            arrange(h)

            let first = await mint(h, Self.tokenA)
            // Past the failure window, so the second call is a real mint, not the remembered failure.
            h.clock.advance(DeviceTokenProvider.failureWindow + 1)
            let second = await mint(h, Self.tokenA)

            XCTAssertNil(first, label)
            XCTAssertNil(second, label)
            XCTAssertEqual(h.routes, routes, label)
            XCTAssertEqual(h.keys.key(for: Self.subA), "key-9", label)
            XCTAssertEqual(h.keys.ops, [.get(Self.subA), .get(Self.subA)], label)
            XCTAssertEqual(h.attester.generateKeyCount, 0, label)
            XCTAssertNil(h.cap(Self.subA), label)
        }
    }

    func testNewKeyCapHoldsForADay() async {
        let h = harness()
        let first = await mint(h, Self.tokenA)
        XCTAssertEqual(first, "device-token-key-1-1")
        let boundAt = h.clock.now

        // An hour later the binding is lost: the key is dropped, and no new one is generated.
        h.clock.advance(3_600)
        h.identity.reply(.assert, .status(400, "Device Not Found"))
        let capped = await mint(h, Self.tokenA)
        XCTAssertNil(capped)
        XCTAssertNil(h.keys.key(for: Self.subA))
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.routes, [.challenge, .attest, .assertChallenge, .assert, .assertChallenge, .assert])

        // Still inside the day: nothing to assert with, and no new key.
        h.clock.advance(86_400 - 3_600 - 1)
        let stillCapped = await mint(h, Self.tokenA)
        XCTAssertNil(stillCapped)
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.identity.requests.count, 6)
        XCTAssertEqual(h.cap(Self.subA), boundAt)

        // 24 h after the last new key, it binds again.
        h.clock.advance(1)
        let rebound = await mint(h, Self.tokenA)
        XCTAssertEqual(rebound, "device-token-key-2-3")
        XCTAssertEqual(h.attester.generateKeyCount, 2)
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-2")
        XCTAssertEqual(h.cap(Self.subA), boundAt.addingTimeInterval(86_400))
    }

    func testLostAttestResponseKeepsTheKeyAndProbes() async {
        let lost: [(String, DeviceCheckStub.Reply)] = [
            ("503", .status(503, "Unavailable")),
            ("timeout", .timeout),
        ]
        for (label, reply) in lost {
            let h = harness()
            h.identity.reply(.attest, reply)

            let unbound = await mint(h, Self.tokenA)
            XCTAssertNil(unbound, label)
            XCTAssertEqual(h.keys.key(for: Self.subA), "key-1", label)
            XCTAssertEqual(h.routes, [.challenge, .attest], label)

            // The next mint's assertion probes whether the binding happened, once the failure window has passed.
            h.clock.advance(DeviceTokenProvider.failureWindow + 1)
            let probed = await mint(h, Self.tokenA)
            XCTAssertEqual(probed, "device-token-key-1-1", label)
            XCTAssertEqual(h.routes, [.challenge, .attest, .assertChallenge, .assert], label)
            XCTAssertEqual(h.identity.requests[3].json["key_id"], "key-1", label)
            XCTAssertEqual(h.attester.generateKeyCount, 1, label)
        }

        // When the probe says the binding never happened, the key goes, and the cap still holds.
        let h = harness()
        h.identity.reply(.attest, .timeout)
        h.identity.reply(.assert, .status(400, "Device Not Found"))
        let unbound = await mint(h, Self.tokenA)
        h.clock.advance(DeviceTokenProvider.failureWindow + 1)
        let probed = await mint(h, Self.tokenA)
        XCTAssertNil(unbound)
        XCTAssertNil(probed)
        XCTAssertNil(h.keys.key(for: Self.subA))
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.routes, [.challenge, .attest, .assertChallenge, .assert])
    }

    // MARK: - The service's key policy

    func testAKeyThePolicyTurnsDownIsDroppedAndTheAccountGetsNoNewOneForThirtyDays() async {
        let h = harness()
        h.identity.reply(.attest, .status(403, #"{"error":"key_policy_rejected","message":"any text"}"#))

        let refused = await mint(h, Self.tokenA)
        XCTAssertNil(refused)
        XCTAssertNil(h.keys.key(for: Self.subA))
        XCTAssertEqual(h.routes, [.challenge, .attest])

        // Nothing is asked or made for the account until the 30 days are over.
        h.clock.advance(30 * 86_400 - 1)
        let waiting = await mint(h, Self.tokenA)
        XCTAssertNil(waiting)
        XCTAssertEqual(h.routes, [.challenge, .attest])
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        // Another account isn't held back.
        let forB = await mint(h, Self.tokenB)
        XCTAssertEqual(forB, "device-token-key-2-1")

        h.clock.advance(1)
        let rebound = await mint(h, Self.tokenA)
        XCTAssertEqual(rebound, "device-token-key-3-2")
    }

    func testAnyOtherRefusalOfAnAttestationKeepsTheKeyAndProbes() async {
        let others: [(Int, String)] = [
            (403, ""), (403, "key_policy_rejected"), (403, #"{"error":"forbidden"}"#),
            (403, #"{"message":"key_policy_rejected"}"#), (400, #"{"error":"key_policy_rejected"}"#),
            (429, #"{"error":"rate_limited"}"#), (500, "Internal error"),
        ]
        for (status, body) in others {
            let label = "\(status) \(body)"
            let h = harness()
            h.identity.reply(.attest, .status(status, body))

            let unbound = await mint(h, Self.tokenA)
            XCTAssertNil(unbound, label)
            XCTAssertEqual(h.keys.key(for: Self.subA), "key-1", label)

            h.clock.advance(DeviceTokenProvider.failureWindow + 1)
            let probed = await mint(h, Self.tokenA)
            XCTAssertEqual(probed, "device-token-key-1-1", label)
            XCTAssertEqual(h.routes, [.challenge, .attest, .assertChallenge, .assert], label)
            XCTAssertEqual(h.attester.generateKeyCount, 1, label)
        }
    }

    // MARK: - What a failure costs

    func testAttestKeyFailureCostsNoStoredKey() async {
        let h = harness()
        h.attester.failNextAttestKey(DCError(.serverUnavailable))

        let token = await mint(h, Self.tokenA)

        XCTAssertNil(token)
        XCTAssertEqual(h.routes, [.challenge])
        XCTAssertEqual(h.attester.calls, [.generateKey, .attestKey("key-1", Self.hash("attest-challenge-1"))])
        XCTAssertNil(h.keys.key(for: Self.subA))
        XCTAssertEqual(h.keys.ops, [.get(Self.subA)])
        XCTAssertEqual(h.cap(Self.subA), h.clock.now)

        // The cap is spent: a retry within the day generates nothing.
        h.clock.advance(DeviceTokenProvider.failureWindow + 1)
        let retry = await mint(h, Self.tokenA)
        XCTAssertNil(retry)
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.routes, [.challenge])
    }

    /// Exactly `User Not Found` to the challenge that precedes a bind is asked about once more, a moment later.
    func testAnAccountTheServiceDoesNotFindIsAskedForOnceMore() async throws {
        let h = harness()
        h.identity.reply(.challenge, .status(400, "User Not Found"))
        let provider = h.provider
        let authToken = Self.tokenA

        let first = Task { await provider.token(for: authToken) }
        // The bound's timer and the wait before the second ask.
        await reach(h.waits.arrivals, 2)
        XCTAssertEqual(h.waits.durations.sorted(), [DeviceTokenProvider.newAccountRetryDelay, 15])
        XCTAssertEqual(h.routes, [.challenge], "nothing is asked again before the wait is over")
        XCTAssertTrue(h.attester.calls.isEmpty, "and no key is made for an answer that may yet come")
        h.waits.fire(try XCTUnwrap(h.waits.durations.firstIndex(of: DeviceTokenProvider.newAccountRetryDelay)))
        let token = await value(of: first)

        XCTAssertEqual(token, "device-token-key-1-1")
        XCTAssertEqual(h.routes, [.challenge, .challenge, .attest, .assertChallenge, .assert])
        XCTAssertEqual(h.attester.generateKeyCount, 1)
    }

    func testAnAccountTheServiceStillDoesNotFindCostsNoKey() async throws {
        let h = harness()
        h.identity.reply(.challenge, .status(400, "User Not Found"), .status(400, "User Not Found"))
        let provider = h.provider
        let authToken = Self.tokenA

        let first = Task { await provider.token(for: authToken) }
        await reach(h.waits.arrivals, 2)
        h.waits.fire(try XCTUnwrap(h.waits.durations.firstIndex(of: DeviceTokenProvider.newAccountRetryDelay)))
        let token = await value(of: first)

        XCTAssertNil(token)
        XCTAssertEqual(h.routes, [.challenge, .challenge], "asked once more, and no further")
        XCTAssertTrue(h.attester.calls.isEmpty)
        XCTAssertNil(h.cap(Self.subA))
        XCTAssertNil(h.keys.key(for: Self.subA))
    }

    func testExpiredSignInCostsNoKey() async {
        let h = harness()
        h.identity.reply(.challenge, .status(401, "Unauthorized"))

        let token = await mint(h, Self.tokenA)

        XCTAssertNil(token)
        XCTAssertEqual(h.routes, [.challenge])
        XCTAssertEqual(h.identity.requests[0].authToken, Self.tokenA)
        XCTAssertTrue(h.attester.calls.isEmpty)
        XCTAssertNil(h.cap(Self.subA))
        XCTAssertNil(h.keys.key(for: Self.subA))
    }

    func testKeychainReadErrorMintsNothing() async {
        let h = harness()
        h.keys.failNextGet(NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)))

        let token = await mint(h, Self.tokenA)

        XCTAssertNil(token)
        XCTAssertTrue(h.identity.requests.isEmpty)
        XCTAssertTrue(h.attester.calls.isEmpty)
        XCTAssertNil(h.cap(Self.subA))
    }

    func testKeychainSaveErrorKeepsKeyInMemory() async {
        let h = harness()
        let saveError = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
        h.keys.failNextSave(saveError)
        h.keys.failNextSave(saveError)

        let first = await mint(h, Self.tokenA)
        XCTAssertEqual(first, "device-token-key-1-1")
        XCTAssertNil(h.keys.key(for: Self.subA))

        // The next mint reuses the key from memory and retries the save, which fails again.
        h.clock.advance(601)
        let second = await mint(h, Self.tokenA)
        XCTAssertEqual(second, "device-token-key-1-2")
        XCTAssertNil(h.keys.key(for: Self.subA))

        // And the one after that saves it.
        h.clock.advance(601)
        let third = await mint(h, Self.tokenA)
        XCTAssertEqual(third, "device-token-key-1-3")
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-1")

        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.keys.ops.filter { if case .save = $0 { true } else { false } },
                       Array(repeating: .save("key-1", Self.subA), count: 3))
        XCTAssertEqual(h.identity.requests.filter { $0.route == .assert }.map { $0.json["key_id"] }, ["key-1", "key-1", "key-1"])
    }

    // MARK: - Bounded

    func testStalledMintReturnsNilWithinTheBound() async {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        h.attester.assertionGate.close()
        let provider = h.provider
        let token = Self.tokenA

        let first = Task { await provider.token(for: token) }
        await reach(h.attester.assertionGate.arrivals, 1)
        await reach(h.waits.arrivals, 1)
        XCTAssertEqual(h.waits.durations, [15])
        h.waits.fire(0)
        let timedOut = await value(of: first)
        XCTAssertNil(timedOut)

        // A second publisher joins the stalled mint instead of starting another.
        let second = Task { await provider.token(for: token) }
        await reach(h.waits.arrivals, 2)
        XCTAssertEqual(h.attester.assertionCallCount, 1)
        XCTAssertEqual(h.routes, [.assertChallenge])

        // Released, the mint answers the caller still waiting and fills the cache.
        h.attester.assertionGate.open()
        let joined = await value(of: second)
        XCTAssertEqual(joined, "device-token-key-9-1")
        let cached = await mint(h, token)
        XCTAssertEqual(cached, "device-token-key-9-1")
        XCTAssertEqual(h.attester.assertionCallCount, 1)
        XCTAssertEqual(h.routes, [.assertChallenge, .assert])
    }

    func testStalledKeychainReturnsNilWithinTheBound() async {
        for stall in ["handle read", "key read"] {
            let h = harness()
            h.keys.set("key-9", for: Self.subA)
            let gate = stall == "handle read" ? h.handleGate : h.keys.getGate
            gate.close()
            addTeardownBlock { gate.open() }
            let provider = h.provider
            let token = Self.tokenA

            // The first mint is stuck inside a synchronous Keychain call.
            let first = Task { await provider.token(for: token) }
            await reach(gate.arrivals, 1)
            // A second publisher's bound still starts: the stalled call doesn't hold the provider.
            let second = Task { await provider.token(for: token) }
            await reach(h.waits.arrivals, 2)
            XCTAssertEqual(h.waits.durations, [15, 15], stall)
            h.waits.fire(0)
            h.waits.fire(1)
            let timedOut = await value(of: first)
            let alsoTimedOut = await value(of: second)
            XCTAssertNil(timedOut, stall)
            XCTAssertNil(alsoTimedOut, stall)
            XCTAssertTrue(h.identity.requests.isEmpty, stall)
            XCTAssertTrue(h.attester.calls.isEmpty, stall)
            XCTAssertEqual(gate.arrivals.recorded, 1, stall)

            // Released, the one mint finishes and fills the cache.
            gate.open()
            let joined = await mint(h, token)
            XCTAssertEqual(joined, "device-token-key-9-1", stall)
            let cached = await mint(h, token)
            XCTAssertEqual(cached, joined, stall)
            XCTAssertEqual(h.routes, [.assertChallenge, .assert], stall)
            XCTAssertEqual(h.attester.calls, [.generateAssertion("key-9", Self.hash("assert-challenge-1"))], stall)
            XCTAssertEqual(h.keys.ops, [.get(Self.subA)], stall)
            XCTAssertEqual(h.handleGate.arrivals.recorded, 1, stall)
            XCTAssertEqual(h.attester.generateKeyCount, 0, stall)
        }
    }

    func testCancelledCallerGetsNilAndTheMintGoesOn() async {
        let h = harness()
        let assertChallenge = h.identity.gate(.assertChallenge)
        assertChallenge.close()
        let provider = h.provider
        let token = Self.tokenA

        // A first mint, suspended after it bound its key.
        let first = Task { await provider.token(for: token) }
        await reach(assertChallenge.arrivals, 1)
        await reach(h.waits.arrivals, 1)
        // Answered at once: the bound is never fired.
        first.cancel()
        let cancelled = await value(of: first)
        XCTAssertNil(cancelled)

        // The mint was not cancelled with its caller: released, it finishes and fills the cache.
        assertChallenge.open()
        let joined = await mint(h, token)
        XCTAssertEqual(joined, "device-token-key-1-1")
        let cached = await mint(h, token)
        XCTAssertEqual(cached, joined)
        XCTAssertEqual(h.routes, [.challenge, .attest, .assertChallenge, .assert])
        XCTAssertEqual(h.attester.generateKeyCount, 1)
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-1")
    }

    // MARK: - A failed mint is remembered

    func testAFailedMintIsRememberedForTheWindow() async {
        XCTAssertEqual(DeviceTokenProvider.failureWindow, 60)
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        h.identity.reply(.assert, .status(401, "Unauthorized"))

        let failed = await mint(h, Self.tokenA)
        XCTAssertNil(failed)
        XCTAssertEqual(h.routes, [.assertChallenge, .assert])
        let attesterCalls = h.attester.calls

        // Within the window: nothing at once, no request, no attester call, no Keychain read.
        h.clock.advance(30)
        let remembered = await mint(h, Self.tokenA)
        XCTAssertNil(remembered)
        XCTAssertEqual(h.routes, [.assertChallenge, .assert])
        XCTAssertEqual(h.attester.calls, attesterCalls)
        XCTAssertEqual(h.keys.ops, [.get(Self.subA)])
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-9")
        XCTAssertEqual(h.attester.generateKeyCount, 0)

        // Past it, a new mint runs.
        h.clock.advance(31)
        let retried = await mint(h, Self.tokenA)
        XCTAssertEqual(retried, "device-token-key-9-2")
        XCTAssertEqual(h.routes, [.assertChallenge, .assert, .assertChallenge, .assert])
    }

    func testAFailureForOneAccountDoesNotSuppressAnother() async {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        h.identity.reply(.assert, .status(503, "Unavailable"))

        let failedA = await mint(h, Self.tokenA)
        XCTAssertNil(failedA)

        // Account B mints at once, inside A's window; A is still remembered.
        h.clock.advance(1)
        let tokenB = await mint(h, Self.tokenB)
        XCTAssertNotNil(tokenB)
        let stillFailedA = await mint(h, Self.tokenA)
        XCTAssertNil(stillFailedA)
        XCTAssertEqual(h.identity.requests.filter { $0.route == .assert }.count, 2)
        XCTAssertEqual(h.keys.key(for: Self.subA), "key-9")
    }

    func testASuccessAfterTheWindowIsCachedAndClearsTheFailure() async {
        let h = harness()
        h.keys.set("key-9", for: Self.subA)
        h.identity.reply(.assert, .status(401, "Unauthorized"))

        let failed = await mint(h, Self.tokenA)
        XCTAssertNil(failed)

        h.clock.advance(DeviceTokenProvider.failureWindow + 1)
        let minted = await mint(h, Self.tokenA)
        XCTAssertEqual(minted, "device-token-key-9-2")
        let requests = h.identity.requests.count

        // Within the reuse window the cache answers: no new request.
        h.clock.advance(599)
        let cached = await mint(h, Self.tokenA)
        XCTAssertEqual(cached, minted)
        XCTAssertEqual(h.identity.requests.count, requests)

        // Past it, a mint runs again: the earlier failure no longer holds anything back.
        h.clock.advance(2)
        let reminted = await mint(h, Self.tokenA)
        XCTAssertEqual(reminted, "device-token-key-9-3")
    }

    func testACapStoppedMintIsNotRememberedAndACallerThatTimedOutRecordsNothing() async {
        // A mint that only met the new-key cap makes no request, and does not hold back the rebind at the cap's end.
        let capped = harness()
        let first = await mint(capped, Self.tokenA)
        XCTAssertNotNil(first)
        capped.clock.advance(3_600)
        capped.identity.reply(.assert, .status(400, "Device Not Found"))
        let dropped = await mint(capped, Self.tokenA)
        XCTAssertNil(dropped)
        capped.clock.advance(86_400 - 3_600 - 1)
        let stillCapped = await mint(capped, Self.tokenA)
        XCTAssertNil(stillCapped)
        capped.clock.advance(1)
        let rebound = await mint(capped, Self.tokenA)
        XCTAssertNotNil(rebound)
        XCTAssertEqual(capped.attester.generateKeyCount, 2)

        // A caller that gave up on a still-running mint records no failure: the mint's own result fills the cache.
        let h = harness()
        let assertChallenge = h.identity.gate(.assertChallenge)
        assertChallenge.close()
        let provider = h.provider
        let token = Self.tokenA
        let caller = Task { await provider.token(for: token) }
        await reach(assertChallenge.arrivals, 1)
        await reach(h.waits.arrivals, 1)
        h.waits.fire(0)
        let timedOut = await value(of: caller)
        XCTAssertNil(timedOut)
        assertChallenge.open()
        let joined = await mint(h, token)
        XCTAssertEqual(joined, "device-token-key-1-1")
        XCTAssertEqual(h.attester.generateKeyCount, 1)
    }

    func testRequestsTimeOutAfterTenSeconds() async {
        XCTAssertEqual(DeviceTokenProvider.requestTimeout, 10)
        XCTAssertEqual(DeviceTokenProvider.maximumWait, 15)
        XCTAssertEqual(DeviceTokenProvider.attestedLifetime, 900)
        XCTAssertEqual(DeviceTokenProvider.defaultMinimumFreshness, 300)
        XCTAssertEqual(DeviceTokenProvider.newKeyInterval, 86_400)

        let h = harness()
        let token = await mint(h, Self.tokenA)

        XCTAssertNotNil(token)
        XCTAssertEqual(h.identity.requests.map(\.timeout), [10, 10, 10, 10])
        XCTAssertEqual(h.waits.durations, [15])
    }
}

// MARK: - Fakes

/// A lock-protected value, for closures that cross isolation.
private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&value) } }
}

/// Counts arrivals and calls back once a count is reached.
final class Arrivals: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var watchers: [(target: Int, action: @Sendable () -> Void)] = []

    var recorded: Int { lock.withLock { count } }

    func record() {
        let ready: [@Sendable () -> Void] = lock.withLock {
            count += 1
            let ready = watchers.filter { $0.target <= count }.map(\.action)
            watchers.removeAll { $0.target <= count }
            return ready
        }
        ready.forEach { $0() }
    }

    func notify(at target: Int, _ action: @escaping @Sendable () -> Void) {
        let now: Bool = lock.withLock {
            if count >= target { return true }
            watchers.append((target, action))
            return false
        }
        if now { action() }
    }
}

/// Holds callers while closed, and counts every caller that arrives.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = true
    private var held: [CheckedContinuation<Void, Never>] = []
    let arrivals = Arrivals()

    func close() { lock.withLock { isOpen = false } }

    func open() {
        let released: [CheckedContinuation<Void, Never>] = lock.withLock {
            isOpen = true
            defer { held = [] }
            return held
        }
        released.forEach { $0.resume() }
    }

    func pass() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let passes: Bool = lock.withLock {
                if isOpen { return true }
                held.append(continuation)
                return false
            }
            arrivals.record()
            if passes { continuation.resume() }
        }
    }
}

/// Blocks the calling thread while closed, as a stalled `SecItem*` call does, and counts every caller.
final class BlockingGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = true
    let arrivals = Arrivals()

    func close() { condition.withLock { isOpen = false } }

    func open() {
        condition.withLock {
            isOpen = true
            condition.broadcast()
        }
    }

    func pass() {
        arrivals.record()
        condition.withLock {
            while !isOpen { condition.wait() }
        }
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    /// Counts the provider's reads.
    let reads = Arrivals()
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
    var closure: @Sendable () -> Date {
        {
            self.reads.record()
            return self.now
        }
    }
}

/// The provider's `wait`: every call suspends until the test fires it, or until it is cancelled.
private final class FakeWait: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [TimeInterval] = []
    private var pending: [Int: CheckedContinuation<Void, Error>] = [:]
    private var fired: Set<Int> = []
    private var cancelled: Set<Int> = []
    let arrivals = Arrivals()

    var durations: [TimeInterval] { lock.withLock { calls } }
    var closure: @Sendable (TimeInterval) async throws -> Void { { try await self.wait($0) } }

    func fire(_ index: Int) {
        let continuation = lock.withLock {
            fired.insert(index)
            return pending.removeValue(forKey: index)
        }
        continuation?.resume()
    }

    private func wait(_ seconds: TimeInterval) async throws {
        let index = lock.withLock {
            calls.append(seconds)
            return calls.count - 1
        }
        arrivals.record()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Outcome { case fired, cancelled, pending }
                let outcome: Outcome = lock.withLock {
                    if fired.contains(index) { return .fired }
                    if cancelled.contains(index) { return .cancelled }
                    pending[index] = continuation
                    return .pending
                }
                switch outcome {
                case .fired: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .pending: break
                }
            }
        } onCancel: {
            let continuation = lock.withLock {
                cancelled.insert(index)
                return pending.removeValue(forKey: index)
            }
            continuation?.resume(throwing: CancellationError())
        }
    }
}

/// App Attest, faked: keys are `key-1`, `key-2`, …; `attestKey` and `generateAssertion` fail on demand, and
/// `generateAssertion` passes through a gate the test can close.
private final class FakeAttester: DeviceAttesting, @unchecked Sendable {
    enum Call: Equatable {
        case generateKey
        case attestKey(String, Data)
        case generateAssertion(String, Data)
    }

    /// Encodes to "++//AQ==": `+`, `/` and padding prove standard padded base64.
    static let attestation = Data([0xFB, 0xEF, 0xFF, 0x01])
    /// The n-th successful assertion; the first encodes to "///+AQ==".
    static func assertion(_ n: Int) -> Data { Data([0xFF, 0xFF, 0xFE, UInt8(n)]) }

    private let lock = NSLock()
    private var supported = true
    private var log: [Call] = []
    private var keys = 0
    private var assertions = 0
    private var attestErrors: [Error] = []
    private var assertionErrors: [Error] = []
    private var keyProbe: (@Sendable () -> Void)?
    let assertionGate = Gate()
    /// `isSupported` blocks its thread while closed, as a stalled call into DeviceCheck would.
    let supportGate = BlockingGate()

    var calls: [Call] { lock.withLock { log } }
    var generateKeyCount: Int { calls.filter { $0 == .generateKey }.count }
    var assertionCallCount: Int { calls.filter { if case .generateAssertion = $0 { true } else { false } }.count }
    /// Assertions that succeeded.
    var assertionCount: Int { lock.withLock { assertions } }

    func setSupported(_ value: Bool) { lock.withLock { supported = value } }
    func failNextAttestKey(_ error: Error) { lock.withLock { attestErrors.append(error) } }
    func failNextAssertion(_ error: Error) { lock.withLock { assertionErrors.append(error) } }
    /// Runs as `generateKey` is called, before it returns.
    func onGenerateKey(_ probe: @escaping @Sendable () -> Void) { lock.withLock { keyProbe = probe } }

    var isSupported: Bool {
        supportGate.pass()
        return lock.withLock { supported }
    }

    func generateKey() async throws -> String {
        let probe: (@Sendable () -> Void)? = lock.withLock {
            log.append(.generateKey)
            return keyProbe
        }
        probe?()
        return lock.withLock {
            keys += 1
            return "key-\(keys)"
        }
    }

    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        let error: Error? = lock.withLock {
            log.append(.attestKey(keyID, clientDataHash))
            return attestErrors.isEmpty ? nil : attestErrors.removeFirst()
        }
        if let error { throw error }
        return Self.attestation
    }

    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        let error: Error? = lock.withLock {
            log.append(.generateAssertion(keyID, clientDataHash))
            return assertionErrors.isEmpty ? nil : assertionErrors.removeFirst()
        }
        await assertionGate.pass()
        if let error { throw error }
        return lock.withLock {
            assertions += 1
            return Self.assertion(assertions)
        }
    }
}

/// The key store, in memory, with failures and a stalled read on demand.
private final class MemoryKeyStore: @unchecked Sendable {
    enum Op: Equatable {
        case get(String)
        case save(String, String)
        case delete(String)
    }

    private let lock = NSLock()
    private var items: [String: String] = [:]
    private var log: [Op] = []
    private var getErrors: [Error] = []
    private var saveErrors: [Error] = []
    private var deleteErrors: [Error] = []
    /// `get` passes through it outside the lock, so a stalled read leaves `ops` and `key(for:)` readable.
    let getGate = BlockingGate()

    var ops: [Op] { lock.withLock { log } }
    func key(for sub: String) -> String? { lock.withLock { items[sub] } }
    func set(_ keyID: String, for sub: String) { lock.withLock { items[sub] = keyID } }
    func failNextGet(_ error: Error) { lock.withLock { getErrors.append(error) } }
    func failNextSave(_ error: Error) { lock.withLock { saveErrors.append(error) } }
    func failNextDelete(_ error: Error) { lock.withLock { deleteErrors.append(error) } }

    var store: DeviceKeyStore {
        DeviceKeyStore(
            get: { sub in try self.get(sub) },
            save: { keyID, sub in try self.save(keyID, sub) },
            delete: { sub in try self.delete(sub) })
    }

    private func get(_ sub: String) throws -> String? {
        lock.withLock { log.append(.get(sub)) }
        getGate.pass()
        return try lock.withLock {
            if !getErrors.isEmpty { throw getErrors.removeFirst() }
            return items[sub]
        }
    }

    private func save(_ keyID: String, _ sub: String) throws {
        try lock.withLock {
            log.append(.save(keyID, sub))
            if !saveErrors.isEmpty { throw saveErrors.removeFirst() }
            items[sub] = keyID
        }
    }

    private func delete(_ sub: String) throws {
        try lock.withLock {
            log.append(.delete(sub))
            if !deleteErrors.isEmpty { throw deleteErrors.removeFirst() }
            items[sub] = nil
        }
    }
}

/// The identity service's four device-check routes. Challenges are `attest-challenge-<n>` and
/// `assert-challenge-<n>`; the device token is a CWT of the account the key belongs to, whose claim `name` is
/// `device-token-<key_id>-<n>`, n counting POST asserts. A key belongs to the account whose token first asked for a
/// challenge before it was used, unless `bind(_:to:)` says otherwise.
private final class DeviceCheckStub: @unchecked Sendable {
    enum Route: Hashable {
        case challenge, assertChallenge, attest, assert, unknown
    }

    enum Reply {
        case status(Int, String)
        case timeout
    }

    struct Request {
        let method: String
        let path: String
        let route: Route
        let authToken: String?
        let contentType: String?
        let json: [String: String]
        /// The body as sent, to see what JSON encoding did to the base64.
        let body: String
        let timeout: TimeInterval
        let cachePolicy: URLRequest.CachePolicy
    }

    private let lock = NSLock()
    private var log: [Request] = []
    private var queued: [Route: [Reply]] = [:]
    private var counts: [Route: Int] = [:]
    private var accounts: [String: String] = [:]
    /// The account of the last challenge.
    private var asking: String?
    private let gates: [Route: Gate] = [
        .challenge: Gate(), .assertChallenge: Gate(), .attest: Gate(), .assert: Gate(), .unknown: Gate(),
    ]

    var requests: [Request] { lock.withLock { log } }
    func reply(_ route: Route, _ replies: Reply...) { lock.withLock { queued[route, default: []] += replies } }
    func gate(_ route: Route) -> Gate { gates[route]! }
    func bind(_ keyID: String, to sub: String) { lock.withLock { accounts[keyID] = sub } }

    /// The device token of `keyID`'s account.
    private func deviceToken(for keyID: String, _ count: Int) -> String {
        let account = lock.withLock { accounts[keyID] ?? asking ?? "" }
        return TestTokens.deviceToken(account: account, name: "device-token-\(keyID)-\(count)")
    }

    var transport: PublishingTransport {
        PublishingTransport { request in try await self.handle(request) }
    }

    private static func route(_ method: String, _ path: String) -> Route {
        switch method {
        case "GET" where path.hasPrefix("/device-check/challenge/"): .challenge
        case "GET" where path.hasPrefix("/device-check/assert-challenge/"): .assertChallenge
        case "POST" where path == "/device-check/attest": .attest
        case "POST" where path == "/device-check/assert": .assert
        default: .unknown
        }
    }

    private func handle(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let method = request.httpMethod ?? "GET"
        let route = Self.route(method, url.path)
        let json = request.httpBody
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
        let (count, queuedReply): (Int, Reply?) = lock.withLock {
            log.append(Request(
                method: method, path: url.path, route: route,
                authToken: request.value(forHTTPHeaderField: "X-Auth-Token"),
                contentType: request.value(forHTTPHeaderField: "Content-Type"),
                json: json, body: request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "",
                timeout: request.timeoutInterval, cachePolicy: request.cachePolicy))
            counts[route, default: 0] += 1
            if let token = request.value(forHTTPHeaderField: "X-Auth-Token") { asking = CWTSubject.sub(fromToken: token) }
            if let keyID = json["key_id"], accounts[keyID] == nil { accounts[keyID] = asking }
            let reply = queued[route]?.isEmpty == false ? queued[route]!.removeFirst() : nil
            return (counts[route]!, reply)
        }
        await gate(route).pass()
        // As URLSession does: a cancelled task's request fails, so a mint that was cancelled cannot pass for one
        // that kept running.
        if Task.isCancelled { throw URLError(.cancelled) }

        let reply: Reply
        if let queuedReply {
            reply = queuedReply
        } else {
            switch route {
            case .challenge: reply = .status(200, #"{"challenge":"attest-challenge-\#(count)"}"#)
            case .assertChallenge: reply = .status(200, #"{"challenge":"assert-challenge-\#(count)"}"#)
            case .attest: reply = .status(200, #"{"success":true}"#)
            case .assert: reply = .status(200, #"{"token":"\#(deviceToken(for: json["key_id"] ?? "?", count))"}"#)
            case .unknown: reply = .status(404, "Not Found")
            }
        }
        switch reply {
        case .timeout:
            throw URLError(.timedOut)
        case .status(let status, let body):
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (Data(body.utf8), response)
        }
    }
}

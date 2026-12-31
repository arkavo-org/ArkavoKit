import ArkavoCatalog
import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import ArkavoPublishing

/// `IrohPublisher` and its catalog service over test doubles: a stub node, a fake iroh node, a fixture passkey that
/// signs, and a clock that only a sleep moves. Nothing here touches the network or reads the archive it is given.
@MainActor
struct PublisherHarness {
    /// 2026-10-19T01:02:03Z.
    nonisolated static let now = Date(timeIntervalSince1970: 1_792_371_723)
    /// An hour after `now`.
    nonisolated static let expiry: UInt32 = 1_792_371_723 + 3600
    nonisolated static let validToken = TestTokens.token(sub: TestTokens.sub, exp: expiry)
    /// The archive's hash and size. `FakeNode`'s push returns the hash by default.
    nonisolated static let hash = String(repeating: "d", count: 64)
    nonisolated static let size: Int64 = 10
    nonisolated static let archive = FileManager.default.temporaryDirectory.appendingPathComponent("archive.tdf")
    nonisolated static let fileName = "Recording 1.mov"

    let sub: String
    let publisher: IrohPublisher
    let catalog: CatalogTagService
    let stub: CatalogStub
    let wire: Wire
    let node: FakeNode
    let passkey: FakePasskey
    let approval: Approval
    let deviceToken: DeviceTokenProbe
    let sealer: TestCatalogSealer
    let clock: Clock
    /// The stored session token, which a test may change while a publish runs.
    let session: Slot<String?>
    /// Runs in each read of the session, as an app's own gate does; nothing by default.
    let sessionRead: Slot<(@Sendable () async -> Void)?>
    /// The campaign id the token names.
    let campaign: Slot<String?>
    /// What reading the archive's `manifest.json` gives.
    let archiveManifest: Slot<Result<Data, any Error>>
    /// How many times the app's node was asked for, and the archive was hashed.
    let nodeStarts = Slot(0)
    let archiveHashes = Slot(0)
    let defaults: UserDefaults
    let published: PublishedContentStore
    let seqs: CatalogSeqStore
    /// What the identity service lists for the passkey a stored catalog is signed with.
    let identityKeys = CatalogSigningFixtures.IdentityKeys()
    /// The recordings' manifests the catalog service keeps.
    let manifests: CatalogManifestDirectory

    /// - Parameter token: The stored session token; an unexpired one of `sub` by default.
    /// - Parameter archiveHash: What hashing the archive gives.
    /// - Parameter nodeFailure: What asking the app for its iroh node throws.
    /// - Parameter sessionToken: Reads the session for `clearCatalog(of:)`; the stored token by default.
    /// - Parameter everyone: The creator's choice of everyone on Arkavo, as the catalog service reads it.
    /// - Parameter paidInEveryoneCatalog: The catalog service's.
    /// - Parameter ingestTimeout: How long a push waits for its ingest; the publisher's default when nil.
    /// - Parameter stub, defaults, manifests: Another harness's, for a second publisher over what the first one left.
    init(for testCase: XCTestCase, sub: String = TestTokens.sub, token: String? = nil,
         expectedNodeID: String? = nil, archiveSize: Int64 = PublisherHarness.size,
         archiveHash: Result<String, any Error> = .success(PublisherHarness.hash),
         archiveManifest: Result<Data, any Error> = .success(CatalogFixtures.recordingManifest),
         nodeFailure: (any Error)? = nil,
         sessionToken: (@Sendable () -> StoredSession)? = nil,
         everyone: @escaping @Sendable (_ sub: String) async throws -> Bool = { _ in false },
         paidInEveryoneCatalog: Bool = false, ingestTimeout: TimeInterval? = nil, stub: CatalogStub? = nil, defaults: UserDefaults? = nil, manifests: CatalogManifestDirectory? = nil) {
        // The fixture attestation names one subject, so the stub checks the bundles of that one alone.
        let stub = stub ?? CatalogStub(sub: sub, verifiesBundles: sub == TestTokens.sub)
        let defaults = defaults ?? ThrowawayDefaults.make(for: testCase)
        let manifests = manifests ?? CatalogFixtures.manifestStore(for: testCase).seeded()
        let session = Slot<String?>(token ?? TestTokens.token(sub: sub, exp: Self.expiry))
        let sessionRead = Slot<(@Sendable () async -> Void)?>(nil)
        let campaign = Slot<String?>(CatalogFixtures.campaignID)
        let archiveManifest = Slot(archiveManifest)
        let (wire, node, clock, approval) = (Wire(), FakeNode(), Clock(), Approval())
        let (deviceToken, sealer, passkey) = (DeviceTokenProbe("device-token-1"), TestCatalogSealer(), FakePasskey())
        // An empty user handle passes for any account.
        if sub != TestTokens.sub { passkey.behavior = .userID(Data()) }
        let (nodeStarts, archiveHashes) = (nodeStarts, archiveHashes)
        let transport = wire.transport(to: stub)
        let published = PublishedContentStore(storage: .userDefaults(defaults), key: TestKeys.published, linksKey: TestKeys.links,
                                              archivesKey: TestKeys.archives)
        let seqs = CatalogSeqStore(storage: .userDefaults(defaults), key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        let catalog = CatalogTagService(
            baseURL: TestServices.node, transport: transport,
            tokenProvider: {
                await sessionRead.value?()
                return session.value
            },
            subProvider: { session.value.flatMap(CWTSubject.sub(fromToken:)) },
            campaignState: { _ in PatreonCampaignState(campaignID: campaign.value) },
            everyoneProvider: everyone, everyoneAudience: true, paidInEveryoneCatalog: paidInEveryoneCatalog,
            blake3: CatalogStub.hash,
            signer: CatalogSigner(identityURL: TestServices.identity, transport: IdentityStub().transport,
                                  assertion: passkey.provider),
            identityKeys: identityKeys, seqs: seqs, sealer: sealer,
            kasURL: CatalogFixtures.kasURL, manifests: manifests, scheme: .shipped, now: { clock.now },
            deviceToken: deviceToken.provide)
        publisher = IrohPublisher(
            serviceURL: TestServices.node, expectedNodeID: expectedNodeID, transport: transport,
            tokenProvider: {
                await sessionRead.value?()
                return session.value
            },
            sessionToken: sessionToken ?? {
                await sessionRead.value?()
                return session.value.map(StoredSession.value) ?? .none
            },
            catalog: catalog,
            node: {
                nodeStarts.change { $0 += 1 }
                if let nodeFailure { throw nodeFailure }
                return node
            },
            published: published, publishEntitlement: TestServices.publishEntitlement, untitled: TestServices.untitled,
            deviceToken: deviceToken.provide, approval: approval, blake3: CatalogStub.hash, now: { clock.now },
            sleep: { try await clock.sleep($0) }, ingestTimeout: ingestTimeout ?? IrohPublisher.defaultIngestTimeout,
            fileSize: { _ in archiveSize },
            fileHash: { _ in
                archiveHashes.change { $0 += 1 }
                return try archiveHash.get()
            },
            recordingManifest: { _ in try archiveManifest.value.get() })
        self.sub = sub
        self.catalog = catalog
        self.stub = stub
        self.wire = wire
        self.node = node
        self.passkey = passkey
        self.approval = approval
        self.deviceToken = deviceToken
        self.sealer = sealer
        self.clock = clock
        self.session = session
        self.sessionRead = sessionRead
        self.campaign = campaign
        self.archiveManifest = archiveManifest
        self.defaults = defaults
        self.published = published
        self.seqs = seqs
        self.manifests = manifests
    }

    /// What this device keeps of the signed-in account's publishes; `testThePublisherReadsTheSignedInAccountsRecords`
    /// holds the publisher's own answers to it.
    var publishedContentIDs: Set<String> {
        session.value.flatMap(CWTSubject.sub(fromToken:)).map(published.contentIDs(sub:)) ?? []
    }

    func isPublished(_ contentID: String) -> Bool { publishedContentIDs.contains(contentID) }

    /// What a publish ended in: an `IrohPublishError` before the commit, a `CatalogCommitFailure` at it, or something
    /// the publisher passed through.
    enum Outcome {
        case published(PublishedEntry)
        case beforeCommit(IrohPublishError)
        case atCommit(CatalogCommitFailure)
        case other(any Error)

        var entry: PublishedEntry? {
            if case .published(let entry) = self { return entry }
            return nil
        }

        var beforeCommit: IrohPublishError? {
            if case .beforeCommit(let error) = self { return error }
            return nil
        }

        var atCommit: CatalogCommitFailure? {
            if case .atCommit(let failure) = self { return failure }
            return nil
        }

        var other: (any Error)? {
            if case .other(let error) = self { return error }
            return nil
        }
    }

    func publish(title: String = "Studio session", fallbackTitle: String = "October 19, 2026 at 1:02 AM",
                 fileName: String = PublisherHarness.fileName,
                 requiredStoredAudience: Set<StoredCatalogAudience.Kind>? = nil,
                 requiredNewAudience: Set<CatalogAudience.Kind>? = nil,
                 phase: @escaping IrohPublisher.PhaseHandler = { _ in },
                 onUploaded: @escaping @Sendable (UnlistedPublication) async -> Void = { _ in }) async -> Outcome {
        do {
            return .published(try await publisher.publish(
                archive: Self.archive, recordingFileName: fileName, title: title, fallbackTitle: fallbackTitle,
                requiredStoredAudience: requiredStoredAudience, requiredNewAudience: requiredNewAudience, phase: phase,
                onUploaded: onUploaded))
        } catch let error as IrohPublishError {
            return .beforeCommit(error)
        } catch let failure as CatalogCommitFailure {
            return .atCommit(failure)
        } catch {
            return .other(error)
        }
    }

    /// Pushes the archive again, as after a refusal that asks for it.
    func uploadAgain(_ publication: CatalogPublication, for account: String = TestTokens.sub, prepared: PreparedCatalogUpdate?,
                     requiredStoredAudience: Set<StoredCatalogAudience.Kind>? = nil,
                     requiredNewAudience: Set<CatalogAudience.Kind>? = nil) async throws -> PublishedEntry {
        try await publisher.uploadAgain(archive: Self.archive, of: publication, for: account, prepared: prepared,
                                        requiredStoredAudience: requiredStoredAudience,
                                        requiredNewAudience: requiredNewAudience)
    }

    /// Every request to the node, less the first `count`, as `METHOD /path`.
    func lines(after count: Int = 0) async -> [String] {
        await stub.requests.dropFirst(count).map(\.line)
    }

    /// The catalog updates sent.
    func puts() async -> [CatalogStub.Request] {
        await stub.requests.filter { $0.line == "PUT /v2/catalogs/\(sub)" }
    }

    /// The questions to the node about whose the archive is.
    func ownerReads() async -> [CatalogStub.Request] {
        await stub.requests.filter { $0.path == "/publish/recordings/\(Self.hash)" }
    }

    func pushes() async -> Int {
        await node.pushes.count
    }

    /// The contentIDs the node's catalog lists; nil with no catalog.
    func listed() async throws -> Set<String>? {
        try await stub.currentCatalog().map { Set($0.entries.map(\.contentID)) }
    }

    /// Each ask for a device token answers another one: `device-token-<n>`.
    func countDeviceTokens() {
        deviceToken.onCall { [unowned deviceToken = self.deviceToken] _ in
            deviceToken.token = "device-token-\(deviceToken.calls.count)"
        }
    }
}

extension PublisherHarness {
    /// A value a test's closures share with it.
    final class Slot<Value: Sendable>: Sendable {
        private let current: Mutex<Value>

        init(_ value: Value) { current = Mutex(value) }

        var value: Value {
            get { current.withLock { $0 } }
            set { current.withLock { $0 = newValue } }
        }

        func change(_ body: (inout Value) -> Void) { current.withLock { body(&$0) } }
    }

    /// A clock that `sleep` advances.
    final class Clock: Sendable {
        private let time = Slot(PublisherHarness.now)
        private let slept = Slot<[TimeInterval]>([])
        private let sleepHook = Slot<(@Sendable () async throws -> Void)?>(nil)

        var now: Date { time.value }
        var sleeps: [TimeInterval] { slept.value }

        func advance(_ seconds: TimeInterval) { time.change { $0 += seconds } }

        /// Runs in each sleep, which ends with what it throws.
        func onSleep(_ hook: @escaping @Sendable () async throws -> Void) { sleepHook.value = hook }

        func sleep(_ seconds: TimeInterval) async throws {
            slept.change { $0.append(seconds) }
            try await sleepHook.value?()
            advance(seconds)
        }
    }

    /// The way to the stub node, for the publisher and its catalog service alike. A test can act before a request
    /// reaches the stub and after the stub took it; what it throws there is the connection's failure.
    final class Wire: Sendable {
        typealias Hook = @Sendable (URLRequest) async throws -> Void

        private let beforeHook = Slot<Hook?>(nil)
        private let afterHook = Slot<Hook?>(nil)

        private let insteadHook = Slot<(@Sendable (URLRequest) -> PublishingTransport.Answer?)?>(nil)
        /// How long the transport's limits last: never over, unless a test says otherwise.
        private let limitHook = Slot<@Sendable (TimeInterval) async throws -> Void> { _ in try await Task.sleep(for: .seconds(600)) }

        /// Answers a request in the stub's place, unless it gives nil.
        func instead(_ hook: @escaping @Sendable (URLRequest) -> PublishingTransport.Answer?) { insteadHook.value = hook }
        func limits(_ wait: @escaping @Sendable (TimeInterval) async throws -> Void) { limitHook.value = wait }
        func before(_ hook: @escaping Hook) { beforeHook.value = hook }
        func after(_ hook: @escaping Hook) { afterHook.value = hook }

        func transport(to stub: CatalogStub) -> PublishingTransport {
            .streaming(wait: { try await self.limitHook.value($0) }, { request in
                try await self.beforeHook.value?(request)
                if let answer = self.insteadHook.value?(request) { return answer }
                let (data, response) = try await stub.transport(request)
                try await self.afterHook.value?(request)
                return .whole(data, response)
            })
        }
    }

    /// The local iroh node: records what it signs and pushes.
    actor FakeNode: PublishingNode {
        static let endpoint = String(repeating: "a1", count: 32)
        private(set) var signed: [Data] = []
        private(set) var pushes: [(file: URL, address: IrohNodeAddress)] = []
        private var pushResult: Result<String, any Error> = .success(PublisherHarness.hash)
        private var failure: (any Error)?
        private var pushHook: (@Sendable () -> Void)?

        func setPushResult(_ result: Result<String, any Error>) { pushResult = result }
        /// Runs in each push, before it answers.
        func onPush(_ hook: @escaping @Sendable () -> Void) { pushHook = hook }
        /// The node can't give its endpoint ID.
        func fail(with error: any Error) { failure = error }

        func endpointID() async throws -> String {
            if let failure { throw failure }
            return Self.endpoint
        }

        func sign(_ message: Data) async throws -> Data {
            signed.append(message)
            return Data(SHA512.hash(data: message))  // 64 bytes, like an Ed25519 signature
        }

        func push(fileURL: URL, to address: IrohNodeAddress) async throws -> String {
            pushes.append((fileURL, address))
            pushHook?()
            return try pushResult.get()
        }
    }

    /// The app's own say before an upload: approves, unless `onCall` throws. It records what it was asked with.
    final class Approval: UploadApproving {
        struct Call: Equatable, Sendable {
            let manifestJSON: Data
            let authToken: String
        }

        private let asked = Slot<[Call]>([])
        private let hook = Slot<(@Sendable (_ number: Int) async throws -> Void)?>(nil)

        var calls: [Call] { asked.value }

        /// Runs on each call with its number, counted from 1. What it throws refuses the upload; nil approves again.
        func onCall(_ hook: (@Sendable (_ number: Int) async throws -> Void)?) { self.hook.value = hook }

        func approve(manifestJSON: Data, authToken: String) async throws {
            asked.change { $0.append(Call(manifestJSON: manifestJSON, authToken: authToken)) }
            try await hook.value?(asked.value.count)
        }
    }

    /// An error of the app's own.
    struct AppError: Error, Equatable {
        let code: Int
    }
}

// The calls of the tests that hold no catalog to an audience.

extension IrohPublisher {
    @discardableResult
    func list(_ publication: CatalogPublication, for account: String = TestTokens.sub,
              phase: @escaping PhaseHandler = { _ in }) async throws -> PublishedEntry {
        try await list(publication, for: account, requiredStoredAudience: nil, requiredNewAudience: nil, phase: phase)
    }

    @discardableResult
    func list(_ unlisted: UnlistedPublication, phase: @escaping PhaseHandler = { _ in }) async throws -> PublishedEntry {
        try await list(unlisted, requiredStoredAudience: nil, requiredNewAudience: nil, phase: phase)
    }

    func remove(contentID: String, phase: @escaping CatalogTagService.PhaseHandler = { _ in }) async throws {
        try await remove(contentID: contentID, for: TestTokens.sub, phase: phase)
    }
}

extension CatalogTagService {
    func prepare(_ change: CatalogChange, for account: String = TestTokens.sub,
                 beforeSigning: @escaping @Sendable (_ token: String) async throws -> Void,
                 phase: @escaping PhaseHandler = { _ in }) async throws -> PreparedCatalogUpdate {
        try await prepare(change, for: account, requiredStoredAudience: nil, requiredNewAudience: nil,
                          beforeSigning: beforeSigning, phase: phase)
    }

    @discardableResult
    func rename(contentID: String, title: RecordingTitle) async throws -> Bool {
        try await rename(contentID: contentID, title: title, for: TestTokens.sub)
    }

    func remove(contentID: String) async throws { try await remove(contentID: contentID, for: TestTokens.sub) }
    func removeAll() async throws -> Bool { try await removeAll(for: TestTokens.sub) }
    func hasCatalog() async throws -> Bool { try await hasCatalog(for: TestTokens.sub) }
}

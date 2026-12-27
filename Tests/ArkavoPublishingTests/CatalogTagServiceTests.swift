import ArkavoCatalog
import OpenTDFKit
import XCTest
@testable import ArkavoPublishing

/// The harness of the `CatalogTagService` tests: a service over the stateful stub node (whose `PUT /v2` runs
/// `BundleVerifier`), the identity stub, a passkey that signs real assertions and a sealer that writes real ZTDFs to a
/// test KAS. No network.
@MainActor
class CatalogTagServiceTestCase: XCTestCase {
    let sub = CatalogFixtures.sub
    let policyID = CatalogFixtures.policyID
    /// 2026-10-19T01:02:03Z.
    nonisolated static let now = Date(timeIntervalSince1970: 1_792_371_723)
    static let validToken = TestTokens.token(sub: TestTokens.sub, exp: 1_792_371_723 + 3600)
    /// The index hash of a pointer no test compares with an index.
    static let indexHash = String(repeating: "ab", count: 32)

    @MainActor final class PhaseLog {
        private(set) var phases: [CatalogUpdatePhase] = []

        func append(_ phase: CatalogUpdatePhase) { phases.append(phase) }
    }

    struct Harness {
        let service: CatalogTagService
        let stub: CatalogStub
        let identity: IdentityStub
        let fake: FakePasskey
        /// The identity service's keys, and how often they were asked for.
        let identityKeys: CatalogSigningFixtures.IdentityKeys
        let seqs: CatalogSeqStore
        let storage: any PublishingStorage
        let sealer: TestCatalogSealer
        /// The manifests this device keeps.
        let manifests: CatalogManifestDirectory
        let phases = PhaseLog()
        /// What the service's token, `sub` and campaign providers answer; a test may change them between steps.
        let credentials: Credentials
        /// The service's device-token provider: records the passkey tokens it is asked for.
        let deviceToken: DeviceTokenProbe
    }

    /// - Parameter token: nil stores no token. `subject: nil` gives no `sub`; `campaign: nil` no campaign id.
    /// - Parameter clock: The service's clock; `now` by default.
    /// - Parameter archives: The recordings on this device, another source of manifests.
    /// - Parameter storage: What this device keeps between launches; empty by default.
    /// - Parameter stub: Another harness's node, for a second device of the account.
    /// - Parameter manifests: The kept manifests; by default a fresh store holding the fixture manifest under every
    ///   fixture hash (`seeded()`).
    func harness(token: String? = validToken, subject: String? = CatalogFixtures.sub,
                 campaign: String? = CatalogFixtures.campaignID, clock: (@Sendable () -> Date)? = nil,
                 deviceToken: String? = nil, archives: FakeArchives = FakeArchives(),
                 manifests: CatalogManifestDirectory? = nil, scheme: ContentMarkingScheme = .shipped,
                 storage: any PublishingStorage = MemoryStorage(), stub: CatalogStub? = nil) -> Harness {
        let stub = stub ?? CatalogStub(sub: sub)
        let identityKeys = CatalogSigningFixtures.IdentityKeys()
        let identity = IdentityStub()
        let fake = FakePasskey()
        let sealer = TestCatalogSealer()
        let manifests = manifests ?? CatalogFixtures.manifestStore(for: self).seeded()
        let credentials = Credentials(token: token, sub: sub, campaign: campaign)
        if subject != sub { credentials.sub = subject }
        let probe = DeviceTokenProbe(deviceToken)
        let service = Self.makeService(
            stub: stub, identity: identity, assertion: fake.provider, identityKeys: identityKeys, storage: storage,
            credentials: credentials,
            sealer: sealer, manifests: manifests, archives: archives, scheme: scheme, clock: clock, deviceToken: probe)
        return Harness(service: service, stub: stub, identity: identity, fake: fake, identityKeys: identityKeys,
                       seqs: CatalogSeqStore(storage: storage, key: TestKeys.seq, confirmedKey: TestKeys.confirmed),
                       storage: storage, sealer: sealer, manifests: manifests,
                       credentials: credentials, deviceToken: probe)
    }

    /// Built outside the main actor, so the injected closures are not tied to the test's isolation.
    private nonisolated static func makeService(
        stub: CatalogStub, identity: IdentityStub, assertion: @escaping CatalogAssertionProvider,
        identityKeys: CatalogSigningFixtures.IdentityKeys, storage: any PublishingStorage,
        credentials: Credentials, sealer: TestCatalogSealer, manifests: CatalogManifestDirectory, archives: FakeArchives,
        scheme: ContentMarkingScheme, clock: (@Sendable () -> Date)?, deviceToken: DeviceTokenProbe
    ) -> CatalogTagService {
        CatalogTagService.test(
            stub: stub, identity: identity, assertion: assertion, identityKeys: identityKeys, storage: storage,
            tokenProvider: { credentials.token }, subProvider: { credentials.sub },
            campaignProvider: { credentials.campaign }, sealer: sealer, manifests: manifests, archives: archives,
            scheme: scheme, now: clock ?? { now }, deviceToken: deviceToken.provide)
    }

    // MARK: - Helpers

    func upsert(_ h: Harness, _ publication: CatalogPublication) async throws {
        let log = h.phases
        try await h.service.upsert(publication, phase: { await log.append($0) })
    }

    func remove(_ h: Harness, _ contentID: String) async throws {
        let log = h.phases
        try await h.service.remove(contentID: contentID, for: sub, phase: { await log.append($0) })
    }

    func prepare(_ h: Harness, _ change: CatalogChange, for account: String = TestTokens.sub) async throws -> PreparedCatalogUpdate {
        let log = h.phases
        return try await h.service.prepare(change, for: account, beforeSigning: { _ in }, phase: { await log.append($0) })
    }

    func commit(_ h: Harness, _ prepared: PreparedCatalogUpdate) async throws {
        let log = h.phases
        try await h.service.commit(prepared, phase: { await log.append($0) })
    }

    /// The request lines from index `from` on.
    func lines(_ h: Harness, from: Int = 0) async -> [String] {
        Array(await h.stub.requests.map(\.line).dropFirst(from))
    }

    func publication(_ contentID: String, hash: String = CatalogFixtures.hashA, title: String = "Studio session",
                     manifest: Data = CatalogFixtures.recordingManifest, replacing: [String] = []) -> CatalogPublication {
        CatalogFixtures.publication(contentID, hash: hash, title: title, manifest: manifest, replacing: replacing)
    }

    /// Stores a catalog listing `contentIDs` (version 1, `hashA`) at `seq`, and returns its envelope.
    @discardableResult
    func seed(_ h: Harness, seq: UInt64, listing contentIDs: [String]) async throws -> Data {
        let envelope = try await CatalogFixtures.envelope(listing: contentIDs)
        await h.stub.setPointer(seq: seq, envelope: envelope)
        return envelope
    }

    /// Stores a catalog listing `contentIDs` (version 1), each with its own payload hash, at `seq`.
    @discardableResult
    func seed(_ h: Harness, seq: UInt64, listing contentIDs: [String], hashes: [String]) async throws -> Data {
        var entries: [ArkavoCatalog.CreatorCatalog.Entry] = []
        for (contentID, hash) in zip(contentIDs, hashes) {
            entries.append(try await CatalogFixtures.entry(contentID, hash: hash))
        }
        let envelope = try await CatalogFixtures.envelope(entries)
        await h.stub.setPointer(seq: seq, envelope: envelope)
        return envelope
    }

    func documentLine(_ envelope: Data) -> String {
        "GET /catalog-documents/\(CatalogStub.hash(envelope))"
    }

    func v2Puts(_ h: Harness) async -> [CatalogStub.Request] {
        await h.stub.requests.filter { $0.line == "PUT /v2/catalogs/\(sub)" }
    }

    func nodePuts(_ h: Harness) async -> Int {
        await h.stub.requests.filter { $0.method == "PUT" }.count
    }

    /// The contentIDs the catalog in each `PUT /v2` lists.
    func putContentIDs(_ h: Harness) async throws -> [[String]] {
        var listed: [[String]] = []
        for put in await v2Puts(h) { listed.append(try await put.sentCatalog().entries.map(\.contentID)) }
        return listed
    }

    func expect(_ expected: CatalogTagError, _ context: String = "", file: StaticString = #filePath, line: UInt = #line,
                _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(context): expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CatalogTagError, expected, context, file: file, line: line)
        }
    }

    /// Nothing was prompted, nothing went to the identity service, nothing was uploaded, and no phase after the read was
    /// reported.
    func assertNothingSigned(_ h: Harness, _ context: String = "", file: StaticString = #filePath,
                             line: UInt = #line) async {
        XCTAssertTrue(h.fake.prompts.isEmpty, "\(context): prompted", file: file, line: line)
        let identityRequests = await h.identity.requests.count
        XCTAssertEqual(identityRequests, 0, "\(context): asked the identity service", file: file, line: line)
        let puts = await nodePuts(h)
        XCTAssertEqual(puts, 0, "\(context): uploaded", file: file, line: line)
        XCTAssertFalse(h.phases.phases.contains { $0 != .readingCatalog }, "\(context): reported a later phase",
                       file: file, line: line)
    }

    /// A harness for an account with no Patreon campaign: its kept manifests are the creator-only recording's.
    func creatorHarness() throws -> Harness {
        let manifests = CatalogFixtures.manifestStore(for: self)
        for hash in [CatalogFixtures.hashA, CatalogFixtures.hashB, CatalogFixtures.hashC] {
            try manifests.store(CatalogFixtures.creatorManifest, for: hash)
        }
        return harness(campaign: nil, manifests: manifests)
    }

    /// An entry protected for the creator's own account, with `hash`.
    func creatorEntry(_ contentID: String, hash: String, title: String = "Studio session") async throws
        -> ArkavoCatalog.CreatorCatalog.Entry {
        try await CatalogFixtures.entry(contentID, hash: hash, title: title, manifest: CatalogFixtures.creatorManifest,
                                        attributeFQNs: [CatalogFixtures.creatorFQN])
    }

    /// The attributes of the last envelope the service sealed.
    func lastEnvelopeAttributes(_ h: Harness) throws -> [String] {
        try CatalogFixtures.attributes(of: try XCTUnwrap(h.sealer.envelopeSeals.last).ztdf)
    }

    /// A harness whose live catalog lists `rec-old`, with an RSA-wrapped key (its metadata's, and the one in the manifest
    /// kept for its payload `hashC`), and `rec-a`, unmarked.
    func markedCatalog() async throws -> Harness {
        let h = harness()
        try h.manifests.store(CatalogFixtures.rsaRecordingManifest, for: CatalogFixtures.hashC)
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-old", hash: CatalogFixtures.hashC, legacyRSAMetadata: true),
            try await CatalogFixtures.entry("rec-a"),
        ]))
        return h
    }
}

/// The `/2` catalog cycle of `CatalogTagService`: read with the bearer token, open the envelope, merge, build and seal the
/// entry's metadata, re-seal the envelope, check it, sign the pointer and `PUT /v2/catalogs`; and every refusal before the
/// passkey prompt.
final class CatalogTagServiceTests: CatalogTagServiceTestCase {
    // MARK: - The cycle

    func testFirstPublishWithNoCatalogStartsEmptyAndSendsIfNoneMatch() async throws {
        let h = harness()
        // This device signed up to seq 12 for a catalog the node no longer has: the first publish still names "no
        // catalog".
        h.seqs.record(sub: sub, seq: 12)
        try await upsert(h, publication("rec-a"))

        let requests = await h.stub.requests
        XCTAssertEqual(requests.map(\.line), [
            "GET /v2/catalogs/\(sub)",
            // After the signature: still no pointer.
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ])
        XCTAssertTrue(h.sealer.opens.isEmpty, "a 404 has no envelope to open")
        let put = try XCTUnwrap(requests.last)
        XCTAssertEqual(put.headers["Authorization"], "Bearer \(Self.validToken)")
        XCTAssertEqual(put.headers["Content-Type"], "application/json")
        XCTAssertEqual(put.headers["If-None-Match"], "*")
        XCTAssertNil(put.headers["If-Match"])
        let body = try put.putBody()
        XCTAssertEqual(body.keys, ["bundle", "document", "index"])
        XCTAssertEqual(body.indexContentIDs, ["rec-a"])
        XCTAssertEqual(body.indexKeys, [["contentID", "payloadHash", "payloadSize", "version"]], "the index has no metadata")
        let catalog = try await put.sentCatalog()
        XCTAssertEqual(catalog.owner, sub)
        XCTAssertEqual(catalog.entries.map(\.contentID), ["rec-a"])
        XCTAssertEqual(catalog.entries.map(\.version), [1])

        let stored = try unwrapped(await h.stub.v2Pointer)
        XCTAssertEqual(stored.seq, 13)
        XCTAssertEqual(stored.owner, sub)
        XCTAssertEqual(stored.issuedAt, Self.now)
        XCTAssertEqual(h.seqs.highest(sub: sub), 13)
        XCTAssertEqual(h.fake.prompts.map(\.challenge), [CatalogSigner.challenge(for: stored.bytes)])
    }

    func testPointerReadSendsTheBearerPastTheURLCacheAndTheEnvelopeFetchSendsNoToken() async throws {
        let h = harness(deviceToken: "device-token-1")
        let envelope = try await seed(h, seq: 2, listing: ["rec-a"])
        try await upsert(h, publication("rec-b"))

        let requests = await h.stub.requests
        let reads = requests.filter { $0.line == "GET /v2/catalogs/\(sub)" }
        XCTAssertEqual(reads.count, 2, "the merge's read and the read before the PUT")
        for read in reads {
            XCTAssertEqual(read.headers["Authorization"], "Bearer \(Self.validToken)")
            XCTAssertNil(read.headers["X-Entity-Token"])
            XCTAssertEqual(read.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(read.headers["Cache-Control"], "no-cache")
        }
        let fetch = try XCTUnwrap(requests.first { $0.line == documentLine(envelope) })
        XCTAssertNil(fetch.headers["Authorization"], "fetches by hash are open: the envelope is ciphertext")
        XCTAssertNil(fetch.headers["X-Entity-Token"])
    }

    func testMergeDecryptsTheCurrentEnvelopeThenReseals() async throws {
        let h = harness()
        let entry = try await CatalogFixtures.entry("rec-a")
        let envelope = try await CatalogFixtures.envelope([entry])
        await h.stub.setPointer(seq: 4, envelope: envelope)

        try await upsert(h, publication("rec-b"))

        XCTAssertEqual(h.sealer.opens.map(\.ztdf), [envelope], "the stored envelope is opened once")
        XCTAssertEqual(h.sealer.opens.map(\.token), [Self.validToken])
        let lines = await lines(h)
        XCTAssertEqual(lines, [
            "GET /v2/catalogs/\(sub)",
            documentLine(envelope),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ])
        let put = try unwrapped(await v2Puts(h).last)
        let body = try put.putBody()
        XCTAssertEqual(body.indexContentIDs, ["rec-a", "rec-b"])
        XCTAssertNotEqual(body.envelope, envelope, "re-sealed")
        XCTAssertEqual(h.sealer.envelopeSeals.count, 1)
        let catalog = try await put.sentCatalog()
        XCTAssertEqual(catalog.entries.map(\.contentID), ["rec-a", "rec-b"])
        XCTAssertEqual(catalog.entry(contentID: "rec-a"), entry, "an entry the change leaves alone keeps its metadata bytes")
        // Each policy uuid is its own: the entries' metadata and the envelope never share one.
        let ids = try (catalog.entries.map(\.metadata) + [body.envelope]).map { try XCTUnwrap(CatalogTDFManifest(ztdf: $0)?.policyID) }
        XCTAssertEqual(Set(ids).count, 3)
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 5)
    }

    func testEnvelopeIsSealedUnderTheCampaignAttributeAlone() async throws {
        let h = harness()
        try await upsert(h, publication("rec-a"))
        try await upsert(h, publication("rec-b"))

        let seals = h.sealer.envelopeSeals
        XCTAssertEqual(seals.count, 2)
        for seal in seals {
            XCTAssertEqual(seal.policy, CatalogTDFPolicy(body: CatalogFixtures.envelopeBody, kasURL: CatalogFixtures.kasURL),
                           "the campaign attribute alone, no dissemination, the recording's KAS")
            XCTAssertEqual(seal.mimeType, CatalogEnvelope.mimeType)
        }
        let put = try unwrapped(await v2Puts(h).last)
        let envelope = try put.putBody().envelope
        let policy = try CatalogFixtures.policy(of: envelope)
        XCTAssertEqual(policy.keys.sorted(), ["body", "uuid"])
        let body = try XCTUnwrap(policy["body"] as? [String: Any])
        XCTAssertEqual((body["dataAttributes"] as? [[String: String]])?.map { $0["attribute"] }, [CatalogFixtures.campaignFQN])
        XCTAssertEqual((body["dissem"] as? [Any])?.count, 0)
        let manifest = try XCTUnwrap(CatalogTDFManifest(ztdf: envelope))
        XCTAssertEqual(manifest.mimeType, CatalogEnvelope.mimeType)
        XCTAssertEqual(manifest.kasURLs, [CatalogFixtures.kasURL])
        // A fresh policy uuid for every seal.
        let ids = try seals.map { try XCTUnwrap(CatalogTDFManifest(ztdf: $0.ztdf)?.policyID) }
        XCTAssertEqual(Set(ids).count, 2)
    }

    func testPointerNamesTheEnvelopeBytes() async throws {
        let h = harness()
        try await seed(h, seq: 2, listing: ["rec-a"])
        try await upsert(h, publication("rec-b"))

        let put = try unwrapped(await v2Puts(h).last)
        let body = try put.putBody()
        XCTAssertEqual(body.pointer.catalogHash, CatalogStub.hash(body.envelope))
        XCTAssertEqual(body.pointer.catalogSize, body.envelope.count)
        XCTAssertEqual(body.pointer.seq, 3)
        XCTAssertEqual(body.envelope, h.sealer.envelopeSeals.last?.ztdf, "the bytes that were sealed, unchanged")
        XCTAssertEqual(h.fake.prompts.map(\.challenge), [CatalogSigner.challenge(for: body.pointer.bytes)])
    }

    func testMetadataPolicyCopiesRecordingAttributesDissemAndKASButNotClassification() async throws {
        let h = harness()
        try await upsert(h, publication("rec-a", title: "Studio session"))

        let seal = try XCTUnwrap(h.sealer.metadataSeals.first)
        XCTAssertEqual(h.sealer.metadataSeals.count, 1)
        XCTAssertEqual(seal.policy.body, CatalogFixtures.recordingBody, "the recording's policy body, byte for byte")
        XCTAssertEqual(seal.policy.kasURL, CatalogFixtures.kasURL)
        XCTAssertEqual(seal.mimeType, CatalogEntryMetadata.mimeType)
        let policy = try CatalogFixtures.policy(of: seal.ztdf)
        XCTAssertEqual(policy.keys.sorted(), ["body", "uuid"], "no arkavo:classification or arkavo:components")
        XCTAssertNotEqual(policy["uuid"] as? String, policyID, "not the recording's own Policy ID")
        let metadataManifest = try XCTUnwrap(CatalogTDFManifest(ztdf: seal.ztdf))
        let recordingManifest = try XCTUnwrap(CatalogTDFManifest(manifestJSON: CatalogFixtures.recordingManifest))
        XCTAssertNoThrow(try CatalogPublicationCheck.check(metadata: metadataManifest, recording: recordingManifest))

        let payload = try CatalogEntryMetadata.decode(seal.plaintext)
        XCTAssertEqual(payload.contentID, "rec-a")
        XCTAssertEqual(payload.version, 1)
        XCTAssertEqual(payload.payloadHash, CatalogFixtures.hashA)
        XCTAssertEqual(payload.title, "Studio session")
        XCTAssertEqual(payload.publishedAt, CatalogFixtures.publishedAt)
        XCTAssertEqual(payload.attributeFQNs, [
            "https://patreon.arkavo.com/attr/campaign/value/1234567",
            "https://patreon.arkavo.com/attr/campaign-tier/value/1234567_free",
            "https://patreon.arkavo.com/attr/campaign-tier/value/1234567_supporter",
            "https://patreon.arkavo.com/attr/campaign-tier/value/1234567_plus",
            "https://patreon.arkavo.com/attr/campaign-tier/value/1234567_founder",
        ])
        // Nested in the entry as its bytes; nothing is uploaded for it.
        let put = try unwrapped(await v2Puts(h).last)
        let entry = try unwrapped(try await put.sentCatalog().entry(contentID: "rec-a"))
        XCTAssertEqual(entry.metadata, seal.ztdf)
        let lines = await lines(h)
        XCTAssertEqual(lines.filter { $0.hasPrefix("PUT") || $0.hasPrefix("POST") }, ["PUT /v2/catalogs/\(sub)"])

        // A dissemination list is copied as it is.
        let dissem = harness()
        let manifest = CatalogFixtures.recordingManifest(attributes: [CatalogFixtures.campaignFQN], dissem: ["viewer@example.com"])
        try dissem.manifests.store(manifest, for: CatalogFixtures.hashB)
        try await upsert(dissem, publication("rec-d", hash: CatalogFixtures.hashB, manifest: manifest))
        let copied = try XCTUnwrap(dissem.sealer.metadataSeals.first)
        XCTAssertEqual(copied.policy.body, try CatalogFixtures.body(of: manifest))
        let body = try XCTUnwrap(CatalogFixtures.policy(of: copied.ztdf)["body"] as? [String: Any])
        XCTAssertEqual(body["dissem"] as? [String], ["viewer@example.com"])
    }

    func testANewPayloadTakesTheNextVersionFromTheRead() async throws {
        let h = harness()
        let listed = try await CatalogFixtures.entry("rec-a", version: 3, hash: CatalogFixtures.hashA)
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope([listed]))

        try await upsert(h, publication("rec-a", hash: CatalogFixtures.hashB))

        let entry = try unwrapped(try await v2Puts(h).last?.sentCatalog().entry(contentID: "rec-a"))
        XCTAssertEqual(entry.version, 4)
        XCTAssertEqual(entry.payloadHash, CatalogFixtures.hashB)
        let metadata = try await CatalogFixtures.metadata(of: entry)
        XCTAssertEqual(metadata.version, 4)
        XCTAssertTrue(metadata.isBound(to: entry))
    }

    func testUnchangedCatalogSealsAndSignsNothing() async throws {
        // A catalog listing rec-a: the same payload again, or removing a contentID it doesn't list.
        let changes: [(String, (Harness) async throws -> Void)] = [
            ("same payload", { try await self.upsert($0, self.publication("rec-a")) }),
            ("unlisted removal", { try await self.remove($0, "rec-z") }),
        ]
        for (reason, change) in changes {
            let h = harness()
            let envelope = try await seed(h, seq: 1, listing: ["rec-a"])
            try await change(h)
            await assertNothingSigned(h, reason)
            XCTAssertTrue(h.sealer.seals.isEmpty, "\(reason): sealed")
            let lines = await h.stub.requests.map(\.line)
            XCTAssertEqual(lines, ["GET /v2/catalogs/\(sub)", documentLine(envelope)], reason)
        }
    }

    func testRemovalResealsWithoutTheEntry() async throws {
        let h = harness()
        let kept = try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB)
        let envelope = try await CatalogFixtures.envelope([try await CatalogFixtures.entry("rec-a"), kept])
        await h.stub.setPointer(seq: 6, envelope: envelope)

        try await remove(h, "rec-a")

        XCTAssertEqual(h.sealer.opens.map(\.ztdf), [envelope])
        XCTAssertTrue(h.sealer.metadataSeals.isEmpty, "a removal builds no metadata")
        let put = try unwrapped(await v2Puts(h).last)
        XCTAssertEqual(put.headers["If-Match"], #""6""#)
        let catalog = try await put.sentCatalog()
        XCTAssertEqual(catalog.entries, [kept], "the remaining entry and its metadata, unchanged")
        XCTAssertEqual(try put.putBody().indexContentIDs, ["rec-b"])
        XCTAssertEqual(h.sealer.envelopeSeals.map(\.policy.kasURL), [CatalogFixtures.kasURL], "the current envelope's KAS")
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving])

        // Removing the last entry seals an empty catalog, under the current envelope's KAS.
        try await remove(h, "rec-b")
        let last = try unwrapped(await v2Puts(h).last)
        try assertEqual(await last.sentCatalog().entries, [])
        XCTAssertEqual(try last.putBody().indexContentIDs, [])
        XCTAssertEqual(h.sealer.envelopeSeals.map(\.policy.kasURL), [CatalogFixtures.kasURL, CatalogFixtures.kasURL])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 8)
    }

    func testRemoveAllSealsAnEmptyCatalogOverEveryEntry() async throws {
        let h = harness()
        let envelope = try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-a"), try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB),
        ])
        await h.stub.setPointer(seq: 6, envelope: envelope)
        let has = try await h.service.hasCatalog()
        XCTAssertTrue(has)

        let log = h.phases
        let cleared = try await h.service.removeAll(for: sub, phase: { await log.append($0) })

        XCTAssertTrue(cleared)
        let put = try unwrapped(await v2Puts(h).last)
        XCTAssertEqual(put.headers["If-Match"], #""6""#)
        try assertEqual(await put.sentCatalog().entries, [])
        XCTAssertEqual(try put.putBody().indexContentIDs, [])
        XCTAssertEqual(h.sealer.envelopeSeals.map(\.policy.kasURL), [CatalogFixtures.kasURL], "the current envelope's KAS")
        XCTAssertTrue(h.sealer.metadataSeals.isEmpty)
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 7)

        // Emptied already: nothing is sealed, signed or sent again.
        let puts = await v2Puts(h).count
        let again = try await h.service.removeAll(for: sub, phase: { await log.append($0) })
        XCTAssertFalse(again)
        let putsAfter = await v2Puts(h).count
        XCTAssertEqual(putsAfter, puts)
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving, .readingCatalog], "no second prompt")
    }

    func testACancelledPromptOrASignInWithoutAnAudienceEmptiesNothing() async throws {
        let cancelled = harness()
        try await seed(cancelled, seq: 3, listing: ["rec-a"])
        cancelled.fake.behavior = .cancel
        await expect(.signingCancelled, "cancel") { _ = try await cancelled.service.removeAll() }
        let puts = await nodePuts(cancelled)
        XCTAssertEqual(puts, 0)
        let stored = await cancelled.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 3, "the catalog is as it was")

        // A catalog exists whose envelope is sealed under an attribute this account can't keep (another account's),
        // and the token names its campaign badly, so there is no audience to seal under either: refused before any
        // prompt. With an envelope attribute of its own, removing everything needs no audience.
        let noAudience = harness(campaign: "12a")
        let foreign = try await CatalogFixtures.envelope(
            [try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA)],
            attribute: CatalogEnvelope.purchaseAttribute(subject: TestTokens.owner))
        await noAudience.stub.setPointer(seq: 3, envelope: foreign)
        let has = try await noAudience.service.hasCatalog()
        XCTAssertTrue(has)
        await expect(.noAudience, "no audience") { _ = try await noAudience.service.removeAll() }
        XCTAssertTrue(noAudience.fake.prompts.isEmpty)

        // An expired token reads nothing.
        let expired = harness(clock: { Date(timeIntervalSince1970: 4_000_000_000) })
        await expect(.tokenExpired, "expired") { _ = try await expired.service.hasCatalog() }
        let requests = await expired.stub.requests.count
        XCTAssertEqual(requests, 0)
    }

    func testARemovalKeepsTheEnvelopesAttributeWhenTheSignInGivesNoAudience() async throws {
        // A token that names its campaign badly gives a listing no audience; taking content down needs none.
        let h = harness(campaign: "12a")
        try await seed(h, seq: 3, listing: ["rec-a", "rec-b"], hashes: [CatalogFixtures.hashA, CatalogFixtures.hashB])
        try await remove(h, "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN])
        let afterRemoval = try await putContentIDs(h)
        XCTAssertEqual(afterRemoval.last, ["rec-b"])
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN])
        let afterClear = try await putContentIDs(h)
        XCTAssertEqual(afterClear.last, [])
        // A listing is still refused, before any request.
        let before = await h.stub.requests.count
        await expect(.noAudience, "publish") { try await upsert(h, publication("rec-c")) }
        let after = await h.stub.requests.count
        XCTAssertEqual(after, before)
    }

    func testAnAccountWithNoCatalogIsAskedOnlyForItsPointer() async throws {
        // No campaign either: an account that never published may have none.
        let h = harness(campaign: nil)
        let has = try await h.service.hasCatalog()
        XCTAssertFalse(has)
        let lines = await h.stub.requests.map(\.line)
        XCTAssertEqual(lines, ["GET /v2/catalogs/\(sub)"])
        XCTAssertTrue(h.sealer.opens.isEmpty)
        XCTAssertTrue(h.phases.phases.isEmpty)
    }

    // MARK: - Refusals before the prompt

    func testNoAudienceRefusesBeforeAnyRequest() async throws {
        // A campaign id that is not numeric never falls back to the creator's own attribute; and with no campaign, a
        // `sub` that can have no creator attribute (`arkavo:<uuid>`, uppercase, not a UUID) has no audience either.
        // That stops a listing; a removal keeps the envelope's attribute and needs none
        // (`testARemovalKeepsTheEnvelopesAttributeWhenTheSignInGivesNoAudience`).
        let cases: [(campaign: String?, subject: String)] = [
            ("", sub), ("abc", sub), ("12a", sub), ("-1", sub), ("1 2", sub), ("\u{0661}\u{0662}", sub),
            (nil, "arkavo:\(sub)"), (nil, sub.uppercased()), (nil, "creator-1"),
        ]
        for entry in cases {
            let context = "campaign \(entry.campaign ?? "nil"), sub \(entry.subject)"
            let h = harness(subject: entry.subject, campaign: entry.campaign)
            try await seed(h, seq: 1, listing: ["rec-a"])
            let before = await h.stub.requests.count
            await expect(.noAudience, "\(context), publish") { try await upsert(h, publication("rec-b")) }
            await expect(.noAudience, "\(context), prepare") {
                _ = try await prepare(h, .list(publication("rec-b")), for: entry.subject)
            }
            let after = await h.stub.requests.count
            XCTAssertEqual(after, before, "\(context): no request")
            XCTAssertTrue(h.sealer.opens.isEmpty, "\(context): nothing sent to the KAS")
            XCTAssertTrue(h.phases.phases.isEmpty, "\(context): no phase")
            await assertNothingSigned(h, context)
        }
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.noAudience), .noAudience)
    }

    // MARK: - A creator with no Patreon campaign

    func testWithNoCampaignTheEnvelopeIsSealedForTheCreatorsOwnAccount() async throws {
        XCTAssertEqual(CatalogFixtures.creatorFQN, "https://arkavo.net/attr/creator/value/\(sub)")
        let h = try creatorHarness()

        // The first publish of an account with no catalog: `CatalogPublicationCheck` passes the sealed envelope.
        try await upsert(h, publication("rec-a", manifest: CatalogFixtures.creatorManifest))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.creatorFQN], "one attribute, and nothing of Patreon's")
        let first = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(first.entries.map(\.contentID), ["rec-a"])
        let metadata = try await CatalogFixtures.metadata(of: first.entries[0])
        XCTAssertEqual(metadata.attributeFQNs, [CatalogFixtures.creatorFQN])
        XCTAssertEqual(h.fake.prompts.count, 1)

        // A second publish, a removal and removing everything all work with no campaign.
        try await upsert(h, publication("rec-b", hash: CatalogFixtures.hashB, manifest: CatalogFixtures.creatorManifest))
        try await remove(h, "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.creatorFQN])
        let afterRemoval = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(afterRemoval.entries.map(\.contentID), ["rec-b"])
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.creatorFQN])
        let afterClear = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertTrue(afterClear.entries.isEmpty)
    }

    func testWithNoCampaignARecordingForAnotherAudienceIsRefused() async throws {
        // A recording protected for Patreon tiers, published by an account whose token names no campaign.
        let h = try creatorHarness()
        await expect(.recordingLacksCreatorAttribute(title: "Tiered take")) {
            try await upsert(h, publication("rec-a", title: "Tiered take", manifest: CatalogFixtures.recordingManifest))
        }
        await assertNothingSigned(h)
        XCTAssertTrue(h.sealer.envelopeSeals.allSatisfy { (try? CatalogFixtures.attributes(of: $0.ztdf)) == [CatalogFixtures.creatorFQN] },
                      "the campaign is never put on the envelope of an account without one")
    }

    func testOnceThereIsACampaignCreatorOnlyEntriesAreRefusedAndCanBeRemoved() async throws {
        // Two recordings published with no campaign; then the token names one.
        let h = try creatorHarness()
        let old = [try await creatorEntry("rec-a", hash: CatalogFixtures.hashA, title: "First take"),
                   try await creatorEntry("rec-b", hash: CatalogFixtures.hashB, title: "Second take")]
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(old, attribute: CatalogFixtures.creatorFQN))
        h.credentials.campaign = CatalogFixtures.campaignID

        // A recording protected for the campaign's tiers: the envelope would be the campaign's, which the listed
        // recordings lack. Refused before any prompt, naming the first of them as listed.
        let tiered = publication("rec-c", hash: CatalogFixtures.hashC, title: "Tiered take")
        await expect(.recordingLacksCampaign(title: "First take", listed: true), "publish") { try await upsert(h, tiered) }
        // Re-protecting one and updating it is refused for the other: the catalog can't hold both audiences.
        let reprotected = publication("rec-a", hash: CatalogFixtures.hashC, title: "First take")
        await expect(.recordingLacksCampaign(title: "Second take", listed: true), "update") { try await upsert(h, reprotected) }
        await assertNothingSigned(h)
        let untouched = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(untouched.entries.map(\.contentID), ["rec-a", "rec-b"], "no entry is dropped")

        // Each removal works: it keeps the attribute the envelope has, so the entries that stay still open with it.
        try await remove(h, "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.creatorFQN], "a removal never re-seals for another audience")
        try await remove(h, "rec-b")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.creatorFQN])
        let emptied = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertTrue(emptied.entries.isEmpty)

        // With nothing of the old audience listed, the campaign's recording publishes under the campaign.
        try await upsert(h, tiered)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN])
        let listed = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(listed.entries.map(\.contentID), ["rec-c"])
    }

    func testWhenTheCampaignIsGoneCampaignEntriesAreRefusedAndCanBeRemoved() async throws {
        // A catalog published with the campaign; then the token names none.
        let h = harness()
        try await seed(h, seq: 2, listing: ["rec-a", "rec-b"])
        h.credentials.campaign = nil

        let own = publication("rec-c", hash: CatalogFixtures.hashC, title: "Own take", manifest: CatalogFixtures.creatorManifest)
        await expect(.recordingLacksCreatorAttribute(title: "Studio session", listed: true)) { try await upsert(h, own) }
        await assertNothingSigned(h)

        // A removal, of one entry or of all, keeps the campaign's attribute: patrons who could open the catalog still
        // can.
        try await remove(h, "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN])
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN])

        // Emptied, the catalog takes the creator's own recording under the creator's own attribute.
        try await upsert(h, own)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.creatorFQN])
    }

    func testEnvelopeAttributeIsOnlyOneAcceptedForTheOwner() async throws {
        let entry = try await CatalogFixtures.entry("rec-a")
        let campaign = try await CatalogFixtures.envelope([entry])
        XCTAssertEqual(CatalogTagService.envelopeAttribute(of: campaign, owner: sub), CatalogFixtures.campaignFQN)
        let own = try await CatalogFixtures.envelope([], attribute: CatalogFixtures.creatorFQN)
        XCTAssertEqual(CatalogTagService.envelopeAttribute(of: own, owner: sub), CatalogFixtures.creatorFQN)
        // Another account's creator attribute, a tier value and a campaign that is not numeric are not envelope
        // attributes.
        let other = CatalogEnvelope.creatorAttribute(subject: TestTokens.owner)
        for attribute in [other, CatalogFixtures.tierFQN, "https://patreon.arkavo.com/attr/campaign/value/12a"] {
            let envelope = try await CatalogFixtures.envelope([], attribute: attribute)
            XCTAssertNil(CatalogTagService.envelopeAttribute(of: envelope, owner: sub), attribute)
        }
        XCTAssertNil(CatalogTagService.envelopeAttribute(of: nil, owner: sub))
        XCTAssertNil(CatalogTagService.envelopeAttribute(of: Data("not a ztdf".utf8), owner: sub))
    }

    func testExpiredTokenRenewsBeforeRewrap() async throws {
        let expired = TestTokens.token(sub: sub, exp: 1_792_371_723 - 1)
        let h = harness(token: expired)
        try await seed(h, seq: 1, listing: ["rec-a"])

        await expect(.tokenExpired) { try await upsert(h, publication("rec-b")) }
        let requests = await h.stub.requests.count
        XCTAssertEqual(requests, 0, "neither the pointer read nor the envelope carries an expired token")
        XCTAssertTrue(h.sealer.opens.isEmpty, "never sent to the KAS")
        XCTAssertTrue(h.phases.phases.isEmpty, "no phase")
        await assertNothingSigned(h)
        XCTAssertNil(h.seqs.highest(sub: sub))
        // The publisher says that such a token needs renewing first, and the refusal maps to an expired sign-in.
        XCTAssertTrue(IrohPublisher.signInNeedsRenewal(token: expired, now: Self.now))
        XCTAssertFalse(IrohPublisher.signInNeedsRenewal(token: Self.validToken, now: Self.now))
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.tokenExpired), .signInExpired)

        // With the renewed token, the merge rewraps with it.
        h.credentials.token = Self.validToken
        try await upsert(h, publication("rec-b"))
        XCTAssertEqual(h.sealer.opens.map(\.token), [Self.validToken])
    }

    func testARecordingWithNoAudienceAttributeIsRefusedBeforeAnythingIsSealed() async throws {
        // No data attribute, a member that is no attribute, and a value that says what the recording shows: none names
        // who can watch.
        let shows = "https://example.com/attr/shows/value/"
        let h = harness(scheme: ContentMarkingScheme(attributePrefixes: [shows]) { _ in ContentMarking() })
        let marking = shows + "nudity"
        for (label, attributes) in [("none", []), ("an empty value", [""]), ("a marking alone", [marking])] as [(String, [String])] {
            await expect(.recordingLacksCampaign(title: "Open take")) {
                try await upsert(h, publication("rec-a", title: "Open take",
                                                manifest: CatalogFixtures.recordingManifest(attributes: attributes)))
            }
            XCTAssertTrue(h.sealer.seals.isEmpty, "\(label): nothing is sealed under a policy with no audience attribute")
        }
        await assertNothingSigned(h)

        // A policy that names an attribute, though not the catalog's, is still judged by the check, after its seal.
        await expect(.recordingLacksCampaign(title: "Old take")) {
            try await upsert(h, publication("rec-b", title: "Old take", manifest: CatalogFixtures.manifestWithoutCampaign))
        }
        XCTAssertEqual(h.sealer.metadataSeals.count, 1)
    }

    func testRecordingWithoutCampaignFQNIsRefusedBeforeThePasskey() async throws {
        let h = harness()
        await expect(.recordingLacksCampaign(title: "Old take")) {
            try await upsert(h, publication("rec-a", title: "Old take", manifest: CatalogFixtures.manifestWithoutCampaign))
        }
        await assertNothingSigned(h)
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.recordingLacksCampaign(title: "Old take")),
                       .recordingLacksCampaign(title: "Old take"))

        // A catalog that already lists one is refused at the next publish and the next removal, naming that recording.
        let listed = harness()
        try listed.manifests.store(CatalogFixtures.manifestWithoutCampaign, for: CatalogFixtures.hashC)
        let old = try await CatalogFixtures.entry(
            "rec-old", hash: CatalogFixtures.hashC, title: "Old take", manifest: CatalogFixtures.manifestWithoutCampaign)
        await listed.stub.setPointer(
            seq: 2, envelope: try await CatalogFixtures.envelope([old, try await CatalogFixtures.entry("rec-a")]))
        let refusal = CatalogTagError.recordingLacksCampaign(title: "Old take", listed: true)
        await expect(refusal, "publish") { try await upsert(listed, publication("rec-b")) }
        await expect(refusal, "removal") { try await remove(listed, "rec-a") }
        await assertNothingSigned(listed)
        XCTAssertEqual(IrohPublishError(catalogError: refusal), .recordingLacksCampaign(title: "Old take", listed: true))
        // Removing the one that lacks the campaign is what clears it.
        try await remove(listed, "rec-old")
        let left = try unwrapped(try await listed.stub.currentCatalog())
        XCTAssertEqual(left.entries.map(\.contentID), ["rec-a"])
    }

    func testMissingRecordingManifestRefusesWithoutAPut() async throws {
        let h = harness()
        // Another device published rec-x: this device has neither its archive nor a kept copy of its manifest.
        let elsewhere = try await CatalogFixtures.entry("rec-x", hash: String(repeating: "99", count: 32),
                                                       title: "From the other device")
        await h.stub.setPointer(
            seq: 3, envelope: try await CatalogFixtures.envelope([try await CatalogFixtures.entry("rec-a"), elsewhere]))

        let refusal = CatalogTagError.missingManifest(contentID: "rec-x", title: "From the other device")
        await expect(refusal, "publish") { try await upsert(h, publication("rec-b")) }
        await expect(refusal, "removal") { try await remove(h, "rec-a") }
        await assertNothingSigned(h)
        XCTAssertEqual(IrohPublishError(catalogError: refusal), .missingManifest(title: "From the other device"))
        // The title came out of the catalog's metadata, so a log line never carries it.
        for logged in ["\(refusal)", "\(IrohPublishError(catalogError: refusal))",
                       "\(CatalogTagError.recordingLacksCampaign(title: "From the other device"))",
                       "\(IrohPublishError.recordingLacksCampaign(title: "From the other device"))",
                       "\(CatalogTagError.recordingLacksCreatorAttribute(title: "From the other device", listed: true))",
                       "\(IrohPublishError.recordingLacksCreatorAttribute(title: "From the other device", listed: true))"] {
            XCTAssertFalse(logged.contains("other device"), logged)
        }
        XCTAssertEqual("\(refusal)", "missingManifest")

        // An entry whose metadata won't open has no title to name it by.
        let unopened = harness()
        let foreign = ArkavoCatalog.CreatorCatalog.Entry(
            contentID: "rec-y", version: 1, payloadHash: String(repeating: "98", count: 32), payloadSize: 10,
            metadata: Data("not a TDF".utf8))
        await unopened.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([foreign]))
        await expect(.missingManifest(contentID: "rec-y", title: nil)) {
            try await upsert(unopened, publication("rec-b"))
        }
        await assertNothingSigned(unopened)
    }

    func testAKASKeyThatCannotSealIsACheckFailureNotAnUnreachableKAS() async throws {
        let h = harness()
        h.sealer.failSeals(with: CatalogTDFError.kasPublicKey)
        do {
            try await upsert(h, publication("rec-a"))
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? CatalogTagError, .unsealable, "\(error)")
            XCTAssertEqual(IrohPublishError(catalogError: error), .catalogChecksFailed)
        }
        await assertNothingSigned(h)

        // A KAS that can't be reached for its key is no refusal: the error passes through and maps to unreachable.
        let failures: [(String, any Error)] = [
            ("offline", URLError(.notConnectedToInternet)), ("KAS 503", KASRewrapError.httpError(503, "")),
        ]
        for (reason, failure) in failures {
            let down = harness()
            down.sealer.failSeals(with: failure)
            do {
                try await upsert(down, publication("rec-a"))
                XCTFail("\(reason): expected the failure")
            } catch {
                XCTAssertNil(error as? CatalogTagError, "\(reason): \(error)")
                XCTAssertEqual(IrohPublishError(catalogError: error), .serviceUnreachable, reason)
            }
            await assertNothingSigned(down, reason)
        }
    }

    func testOtherCheckRefusalsMapToOneError() async throws {
        let cases: [(String, Data)] = [
            ("two KAS URLs", CatalogFixtures.recordingManifest(
                attributes: [CatalogFixtures.campaignFQN], kasURLs: [CatalogFixtures.kasURL, "https://platform.arkavo.net/kas"])),
            ("an untrusted KAS", CatalogFixtures.recordingManifest(
                attributes: [CatalogFixtures.campaignFQN], kasURLs: ["https://kas.example.com"])),
            ("no KAS", CatalogFixtures.recordingManifest(attributes: [CatalogFixtures.campaignFQN], kasURLs: [])),
            ("an unreadable manifest", Data("not a manifest".utf8)),
        ]
        for (reason, manifest) in cases {
            let h = harness()
            do {
                try await upsert(h, publication("rec-a", manifest: manifest))
                XCTFail("\(reason): expected a refusal")
            } catch {
                XCTAssertEqual(IrohPublishError(catalogError: error), .catalogChecksFailed, "\(reason): \(error)")
            }
            await assertNothingSigned(h, reason)
        }
        // A check refusal of the envelope or of an entry's metadata maps the same way.
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.unverifiable(.metadata(0, .policyMismatch))),
                       .catalogChecksFailed)
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.unverifiable(.envelope(.attribute))), .catalogChecksFailed)
    }

    func testOwnEnvelopeThatWillNotOpenRefusesTheUpdate() async throws {
        let refused = harness()
        try await seed(refused, seq: 2, listing: ["rec-a"])
        refused.sealer.failOpens(with: KASRewrapError.accessDenied("forbidden"))
        await expect(.catalogUnopenable, "denied") { try await upsert(refused, publication("rec-b")) }
        await assertNothingSigned(refused, "denied")

        // A KAS answer that names a key access object the request didn't send, or answers one twice, is not an
        // unreachable KAS: the envelope is one that won't open.
        XCTAssertFalse(CatalogTagService.isUnreachable(KASRewrapError.invalidResponse))
        let malformed = harness()
        try await seed(malformed, seq: 2, listing: ["rec-a"])
        malformed.sealer.failOpens(with: KASRewrapError.invalidResponse)
        await expect(.catalogUnopenable, "malformed answer") { try await upsert(malformed, publication("rec-b")) }
        await assertNothingSigned(malformed, "malformed answer")

        // A plaintext that is another owner's document.
        let foreign = harness()
        await foreign.stub.setPointer(
            seq: 2, envelope: try await CatalogFixtures.envelope(listing: ["rec-a"], owner: TestTokens.owner))
        await expect(.catalogUnopenable, "foreign") { try await upsert(foreign, publication("rec-b")) }
        await assertNothingSigned(foreign, "foreign")

        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.catalogUnopenable), .catalogUnopenable)

        // A KAS that can't be reached is no refusal: the error passes through and maps to unreachable, so a retry can
        // succeed later. The live read passes it through too.
        let failures: [(String, any Error)] = [
            ("offline", URLError(.notConnectedToInternet)),
            ("timed out", URLError(.timedOut)),
            ("KAS 503", KASRewrapError.httpError(503, "unavailable")),
        ]
        for (reason, failure) in failures {
            let h = harness()
            try await seed(h, seq: 2, listing: ["rec-a"])
            h.sealer.failOpens(with: failure)
            do {
                try await upsert(h, publication("rec-b"))
                XCTFail("\(reason): expected the failure")
            } catch {
                XCTAssertNil(error as? CatalogTagError, "\(reason): \(error)")
                XCTAssertEqual(IrohPublishError(catalogError: error), .serviceUnreachable, reason)
            }
            await assertNothingSigned(h, reason)
            do {
                _ = try await h.service.readLiveCatalog()
                XCTFail("\(reason): expected the live read to fail")
            } catch {
                XCTAssertNil(error as? CatalogTagError, "\(reason): the read passes it through, \(error)")
            }
        }
    }

    func testNotEntitledToCatalogStopsAtThePrepare() async throws {
        let h = harness()
        await h.stub.setV2Response(status: 403, body: Data(#"{"error":"not entitled to catalog"}"#.utf8))
        await expect(.notEntitledToCatalog) { try await upsert(h, publication("rec-a")) }
        await assertNothingSigned(h)
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.notEntitledToCatalog), .notEntitledToCatalog)

        // Any other 403 is the node's error as it is.
        let other = harness()
        await other.stub.setV2Response(status: 403, body: Data(#"{"error":"catalog does not match token subject"}"#.utf8))
        await expect(.httpFailure(403, "catalog does not match token subject")) { try await upsert(other, publication("rec-a")) }
    }

    func testAFullCatalogIsRefusedBeforeAnySeal() async throws {
        let h = harness()
        let entries = (0..<ArkavoCatalog.CreatorCatalog.maxEntries).map {
            ArkavoCatalog.CreatorCatalog.Entry(contentID: "rec-\($0)", version: 1, payloadHash: CatalogFixtures.hashA,
                                              payloadSize: 10, metadata: Data([1]))
        }
        await h.stub.setPointer(seq: 1, envelope: try await CatalogFixtures.envelope(entries))
        await expect(.catalogFull) { try await upsert(h, publication("rec-new")) }
        XCTAssertTrue(h.sealer.seals.isEmpty)
        await assertNothingSigned(h)
    }

    func testUnreadablePointerOrEnvelopeSignsNothing() async throws {
        let envelope = try await CatalogFixtures.envelope(listing: ["rec-a"])
        let hash = CatalogStub.hash(envelope)
        let indexHash = Self.indexHash
        let good = try CatalogPointer(owner: sub, seq: 12, catalogHash: hash, catalogSize: envelope.count,
                                      indexHash: indexHash, issuedAt: Self.now)
        let goodBody = CatalogSigningFixtures.bundle(pointer: good.bytes).encoded()
        let anotherSub = try CatalogPointer(owner: TestTokens.owner, seq: 12, catalogHash: hash,
                                            catalogSize: envelope.count, indexHash: indexHash, issuedAt: Self.now)
        let wrongSize = try CatalogPointer(owner: sub, seq: 12, catalogHash: hash, catalogSize: envelope.count + 1,
                                           indexHash: indexHash, issuedAt: Self.now)
        let otherEnvelope = try await CatalogFixtures.envelope(listing: ["rec-b"])

        // Control: this pointer and envelope publish, so each case below fails on its one fault.
        let control = harness()
        await control.stub.storeDocument(envelope, hash: hash)
        await control.stub.setV2Response(status: 200, body: goodBody)
        try await upsert(control, publication("rec-b"))
        let controlSeq = await control.stub.v2Pointer?.seq
        XCTAssertEqual(controlSeq, 13)

        let cases: [(String, (CatalogStub) async -> Void)] = [
            ("not a bundle", { stub in
                await stub.storeDocument(envelope, hash: hash)
                await stub.setV2Response(status: 200, body: Data(#"{"pointer":"\#(Base64URL.encode(good.bytes))"}"#.utf8))
            }),
            ("pointer of another sub", { stub in
                await stub.storeDocument(envelope, hash: hash)
                await stub.setV2Response(status: 200, body: CatalogSigningFixtures.bundle(pointer: anotherSub.bytes).encoded())
            }),
            ("envelope 404", { await $0.setV2Response(status: 200, body: goodBody) }),
            ("envelope of another hash", { stub in
                await stub.storeDocument(otherEnvelope, hash: hash)
                await stub.setV2Response(status: 200, body: goodBody)
            }),
            ("envelope of another size", { stub in
                await stub.storeDocument(envelope, hash: hash)
                await stub.setV2Response(status: 200, body: CatalogSigningFixtures.bundle(pointer: wrongSize.bytes).encoded())
            }),
        ]
        for (reason, arrange) in cases {
            let h = harness()
            await arrange(h.stub)
            await expect(.catalogUnreadable, reason) { try await upsert(h, publication("rec-b")) }
            XCTAssertTrue(h.sealer.opens.isEmpty, "\(reason): opened an envelope that failed its checks")
            await assertNothingSigned(h, reason)
        }
    }

    func testPointerReadErrorStatusSignsNothing() async throws {
        let h = harness()
        await h.stub.setV2Response(status: 502, body: Data(#"{"error":"decision unavailable"}"#.utf8))
        await expect(.httpFailure(502, "decision unavailable")) { try await upsert(h, publication("rec-a")) }
        await assertNothingSigned(h)
        let lines = await h.stub.requests.map(\.line)
        XCTAssertEqual(lines, ["GET /v2/catalogs/\(sub)"], "a failed pointer read is not a missing catalog")
    }

    func testAnErrorBodyThatIsNotJSONIsTheFailuresMessage() async throws {
        let h = harness()
        await h.stub.setV2Response(status: 503, body: Data("upstream down".utf8))
        await expect(.httpFailure(503, "upstream down")) { try await upsert(h, publication("rec-a")) }
        await assertNothingSigned(h)
    }

    func testASubWithAColonStaysLiteralInThePath() async throws {
        let h = harness(subject: "arkavo:me")
        // The stub serves another sub's route, so the cycle fails; the request it saw is what matters.
        try? await upsert(h, publication("rec-a"))
        let urls = await h.stub.requests.map(\.url)
        XCTAssertTrue(try XCTUnwrap(urls.first).hasSuffix("/v2/catalogs/arkavo:me"), "\(urls)")
    }

    func testPrepareKeepsThePublishedRecordingsManifest() async throws {
        let h = harness()
        let manifest = CatalogFixtures.recordingManifest(attributes: [CatalogFixtures.campaignFQN])
        let hash = String(repeating: "77", count: 32)
        XCTAssertNil(h.manifests.manifest(payloadHash: hash))
        try await upsert(h, publication("rec-a", hash: hash, manifest: manifest))
        XCTAssertEqual(h.manifests.manifest(payloadHash: hash), manifest, "kept for a later removal or publish")

        // A removal of another entry later checks rec-a from the kept copy, with no publication at hand.
        try await upsert(h, publication("rec-b"))
        try await remove(h, "rec-b")
        let last = try unwrapped(await v2Puts(h).last)
        try assertEqual(await last.sentCatalog().entries.map(\.contentID), ["rec-a"])
    }

    func testAnEntryMissingFromTheStoreIsCheckedFromItsLocalArchiveAndKept() async throws {
        // This device lost its kept copy of rec-x's manifest, but the recording's archive is still on it.
        let hash = String(repeating: "77", count: 32)
        let archives = FakeArchives(["rec-x": (hash, CatalogFixtures.recordingManifest)])
        let h = harness(archives: archives)
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-a"), try await CatalogFixtures.entry("rec-x", hash: hash),
        ]))
        XCTAssertNil(h.manifests.manifest(payloadHash: hash))

        try await upsert(h, publication("rec-b"))

        XCTAssertEqual(archives.lookups, ["rec-x"], "only the entry the store has no copy of")
        XCTAssertEqual(archives.passes, 1)
        XCTAssertEqual(h.manifests.manifest(payloadHash: hash), CatalogFixtures.recordingManifest, "the store is refilled")
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed, [["rec-a", "rec-b", "rec-x"]])

        // The archive is gone now; a removal checks rec-x from the refilled store.
        archives.remove("rec-x")
        try await remove(h, "rec-a")
        XCTAssertEqual(archives.lookups, ["rec-x"], "the kept copy needs no archive")
        XCTAssertEqual(archives.passes, 1, "and no look at the recordings at all")
        let afterRemoval = try await putContentIDs(h)
        XCTAssertEqual(afterRemoval.last, ["rec-b", "rec-x"])
    }

    func testACheckLooksAtTheRecordingsOnceForEveryEntryItHasNoManifestOf() async throws {
        // Three entries this device kept no manifest of: two under Policy IDs, each its own recording's as the check
        // requires of a listed entry, and one under a file-name id.
        let hashes = ["71", "72", "73"].map { String(repeating: $0, count: 32) }
        let ids = [CatalogFixtures.policyID, "rec-x", CatalogFixtures.otherPolicyID]
        let recordings = [CatalogFixtures.recordingManifest, CatalogFixtures.recordingManifest, CatalogFixtures.otherPolicyManifest]
        let archives = FakeArchives([
            ids[0]: (hashes[0], recordings[0]),
            ids[1]: (hashes[1], recordings[1]),
            ids[2]: (hashes[2], recordings[2]),
        ])
        let h = harness(archives: archives)
        var entries = [try await CatalogFixtures.entry("rec-a")]
        for index in ids.indices {
            entries.append(try await CatalogFixtures.entry(ids[index], hash: hashes[index], manifest: recordings[index]))
        }
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(entries))

        try await remove(h, "rec-a")

        XCTAssertEqual(archives.passes, 1, "one pass over the recordings, whatever the number of entries")
        XCTAssertEqual(Set(archives.lookups), Set(ids), "every entry without a kept manifest, in the one pass")
        XCTAssertEqual(archives.lookups.count, ids.count, "each once")
        for (hash, recording) in zip(hashes, recordings) {
            XCTAssertEqual(h.manifests.manifest(payloadHash: hash), recording, "kept once its archive hashed to the entry")
        }
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed.map { Set($0) }, [Set(ids)])
    }

    func testARemovalRecoversARemainingEntrysManifestFromItsArchive() async throws {
        let hash = String(repeating: "76", count: 32)
        let archives = FakeArchives(["rec-x": (hash, CatalogFixtures.recordingManifest)])
        let h = harness(archives: archives)
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-a"), try await CatalogFixtures.entry("rec-x", hash: hash),
        ]))

        try await remove(h, "rec-a")

        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed, [["rec-x"]])
        XCTAssertEqual(h.manifests.manifest(payloadHash: hash), CatalogFixtures.recordingManifest)
    }

    func testAnArchiveOfAnotherHashCountsAsMissing() async throws {
        // The recording was re-protected since it was published: its archive is another payload.
        let listedHash = String(repeating: "75", count: 32)
        let archives = FakeArchives(["rec-x": (String(repeating: "74", count: 32), CatalogFixtures.recordingManifest)])
        let h = harness(archives: archives)
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-a"), try await CatalogFixtures.entry("rec-x", hash: listedHash, title: "Re-protected"),
        ]))

        await expect(.missingManifest(contentID: "rec-x", title: "Re-protected"), "publish") {
            try await upsert(h, publication("rec-b"))
        }
        // A removal of another entry checks rec-x, which remains; removing rec-x itself leaves nothing of it to check.
        await expect(.missingManifest(contentID: "rec-x", title: "Re-protected"), "removal") {
            try await remove(h, "rec-a")
        }
        await assertNothingSigned(h)
        XCTAssertNil(h.manifests.manifest(payloadHash: listedHash), "nothing kept from an archive of another payload")
    }

    func testPublishingAnUnchangedPayloadKeepsItsManifest() async throws {
        let hash = String(repeating: "73", count: 32)
        let manifest = CatalogFixtures.recordingManifest(attributes: [CatalogFixtures.campaignFQN])
        let h = harness()
        await h.stub.setPointer(seq: 1, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-a", hash: hash),
        ]))
        XCTAssertNil(h.manifests.manifest(payloadHash: hash))

        try await upsert(h, publication("rec-a", hash: hash, manifest: manifest))

        await assertNothingSigned(h, "unchanged")
        XCTAssertEqual(h.manifests.manifest(payloadHash: hash), manifest, "the same payload proves the same archive")
    }
}

import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// A catalog for everyone that lists free and paid recordings, and how a listed catalog is opened to everyone. The
/// catalog cycle runs against the stub node, a passkey that signs real assertions and a sealer that writes real ZTDFs, so
/// `CatalogPublicationCheck` judges every envelope. No network.
@MainActor
final class FreeOrPaidPublishTests: XCTestCase {
    private let sub = CatalogFixtures.sub
    private var officialFQN: String { CatalogEnvelope.officialAttribute(subject: sub) }
    private let purchaseFQN = CatalogFixtures.purchaseFQN
    private let campaignFQN = CatalogFixtures.campaignFQN
    private let goldFQN = "https://patreon.arkavo.com/attr/campaign-tier/value/\(CatalogFixtures.campaignID)_gold"
    /// 2026-10-19T01:02:03Z.
    private nonisolated static let now = Date(timeIntervalSince1970: 1_792_371_723)
    private static let validToken = TestTokens.token(sub: TestTokens.sub, exp: 1_792_371_723 + 3600)

    private var free: Data { CatalogFixtures.recordingManifest(attributes: [officialFQN]) }
    private var paid: Data { CatalogFixtures.recordingManifest(attributes: [officialFQN, purchaseFQN]) }
    private var paidTier: Data { CatalogFixtures.recordingManifest(attributes: [officialFQN, campaignFQN, goldFQN]) }

    // MARK: - The harness

    private final class Prompts: @unchecked Sendable {
        private let lock = NSLock()
        private var prompts = 0

        var count: Int { lock.withLock { prompts } }
        func note() { lock.withLock { prompts += 1 } }
    }

    /// The creator's choice of everyone on Arkavo on this device, and the platform's answer to it.
    private final class Choice: @unchecked Sendable {
        private let lock = NSLock()
        private var everyone: Bool
        private var off = false
        private var refused: EveryoneAudienceRefusal?
        private var forbidden = false

        init(_ everyone: Bool) { self.everyone = everyone }

        /// False without `turnOff()` is a device where the creator never made the choice.
        var isOn: Bool {
            get { lock.withLock { everyone } }
            set { lock.withLock { everyone = newValue } }
        }
        /// What the platform refuses the choice with; nil permits it.
        var refusal: EveryoneAudienceRefusal? {
            get { lock.withLock { refused } }
            set { lock.withLock { refused = newValue } }
        }

        /// Turns the choice off, as the creator does.
        func turnOff() { lock.withLock { (everyone, off) = (false, true) } }
        /// From here on, asking for the choice fails the test.
        func forbid() { lock.withLock { forbidden = true } }

        func answer() throws -> Bool {
            if lock.withLock({ forbidden }) { XCTFail("the choice, and so the platform, was asked") }
            if let refusal { throw refusal }
            return isOn
        }

        func mayClose() -> Bool { lock.withLock { off } }
    }

    /// What the platform answers about the account, and how often it was asked.
    private final class Platform: @unchecked Sendable {
        private let lock = NSLock()
        private var current: EveryoneAudienceAnswer
        private var asked = 0

        init(_ answer: EveryoneAudienceAnswer) { current = answer }

        var answer: EveryoneAudienceAnswer {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
        var questions: Int { lock.withLock { asked } }

        func ask() -> EveryoneAudienceAnswer {
            lock.withLock {
                asked += 1
                return current
            }
        }
    }

    /// The stored choice of a device where nothing was chosen; `remembers` is its `remembersTurnedOff`.
    private func freshDevice(_ platform: Platform, remembers: Bool = true) -> CatalogAudienceChoice {
        CatalogAudienceChoice(storage: .userDefaults(ThrowawayDefaults.make(for: self)), key: TestKeys.everyone,
                              permission: EveryoneAudiencePermission { _ in platform.ask() },
                              isEnabled: true, remembersTurnedOff: remembers)
    }

    private struct Harness {
        let service: CatalogTagService
        let stub: CatalogStub
        let sealer: TestCatalogSealer
        let manifests: CatalogManifestDirectory
        let prompts: Prompts
        let everyone: Choice
        let credentials: Credentials
    }

    /// A service for an account whose token names `campaign`. `purchase` is the service's `usesPurchaseAttribute`, `paid`
    /// its `paidInEveryoneCatalog`, and `state` what the token says of the campaign when it isn't what `campaign` gives.
    /// `device` is a device's stored choice, asked in place of `everyone`.
    private func harness(everyone: Bool = true, campaign: String? = nil, paid: Bool = true, purchase: Bool = true,
                         state: PatreonCampaignState? = nil, device: CatalogAudienceChoice? = nil,
                         scheme: ContentMarkingScheme = .shipped) -> Harness {
        let manifests = CatalogFixtures.manifestStore(for: self)
        let stub = CatalogStub(sub: sub)
        let sealer = TestCatalogSealer()
        let prompts = Prompts()
        let choice = Choice(everyone)
        let credentials = Credentials(token: Self.validToken, sub: sub, campaign: campaign)
        let service = Self.makeService(stub: stub, defaults: ThrowawayDefaults.make(for: self), credentials: credentials,
                                       sealer: sealer, manifests: manifests, prompts: prompts, everyone: choice, paid: paid,
                                       purchase: purchase, state: state, device: device, scheme: scheme)
        return Harness(service: service, stub: stub, sealer: sealer, manifests: manifests, prompts: prompts,
                       everyone: choice, credentials: credentials)
    }

    /// Built outside the main actor, so the injected closures are not tied to the test's isolation.
    private nonisolated static func makeService(
        stub: CatalogStub, defaults: UserDefaults, credentials: Credentials, sealer: TestCatalogSealer,
        manifests: CatalogManifestDirectory, prompts: Prompts, everyone: Choice, paid: Bool,
        purchase: Bool, state: PatreonCampaignState?, device: CatalogAudienceChoice?, scheme: ContentMarkingScheme
    ) -> CatalogTagService {
        CatalogTagService.test(
            stub: stub,
            assertion: { challenge, allowed in
                prompts.note()
                return try await CatalogFixtures.signingPasskey(challenge, allowed)
            },
            storage: .userDefaults(defaults), tokenProvider: { credentials.token }, subProvider: { credentials.sub },
            campaignProvider: { credentials.campaign }, campaignStateProvider: state.map { state in { @Sendable _ in state } },
            usesPurchaseAttribute: purchase,
            everyoneProvider: { sub in
                if let device { return try await device.isEveryone(sub: sub) }
                return try everyone.answer()
            },
            mayCloseCatalog: { sub in
                if let device { return try await device.mayCloseCatalog(sub: sub) }
                return everyone.mayClose()
            },
            everyoneAudience: true, paidInEveryoneCatalog: paid,
            sealer: sealer, manifests: manifests, scheme: scheme, now: { now })
    }

    private struct Listed {
        let contentID: String
        let hash: String
        let title: String
        let manifest: Data
    }

    private func recording(_ contentID: String, _ hash: String, _ title: String, _ manifest: Data) -> Listed {
        Listed(contentID: contentID, hash: hash, title: title, manifest: manifest)
    }

    /// Puts a published catalog of `listed` on the node, sealed under `attribute`, with each recording's manifest kept.
    private func seed(_ h: Harness, seq: UInt64 = 2, _ listed: [Listed], attribute: String) async throws {
        var entries: [ArkavoCatalog.CreatorCatalog.Entry] = []
        for item in listed {
            entries.append(try await CatalogFixtures.entry(
                item.contentID, hash: item.hash, title: item.title, manifest: item.manifest,
                attributeFQNs: try XCTUnwrap(PolicyAttributes.read(manifestJSON: item.manifest))))
            try h.manifests.store(item.manifest, for: item.hash)
        }
        await h.stub.setPointer(seq: seq, envelope: try await CatalogFixtures.envelope(entries, attribute: attribute))
    }

    private func publish(_ h: Harness, _ item: Listed, replacing: [String] = []) async throws {
        try await h.service.upsert(CatalogFixtures.publication(item.contentID, hash: item.hash, title: item.title,
                                                               manifest: item.manifest, replacing: replacing))
    }

    private func stored(_ h: Harness) async throws -> ArkavoCatalog.CreatorCatalog {
        let catalog = try await h.stub.currentCatalog()
        return try XCTUnwrap(catalog)
    }

    private func storedAttribute(_ h: Harness) async -> String? {
        CatalogTagService.envelopeAttribute(of: await h.stub.currentEnvelope, owner: sub)
    }

    /// The attributes each stored entry's metadata is sealed under, by contentID, and that it says the same itself.
    private func metadataAttributes(_ h: Harness) async throws -> [String: [String]] {
        var attributes: [String: [String]] = [:]
        for entry in try await stored(h).entries {
            attributes[entry.contentID] = try CatalogFixtures.attributes(of: entry.metadata)
            let metadata = try await CatalogFixtures.metadata(of: entry)
            XCTAssertEqual(metadata.attributeFQNs, attributes[entry.contentID], entry.contentID)
        }
        return attributes
    }

    private func puts(_ h: Harness) async -> Int { await h.stub.requests.filter { $0.method == "PUT" }.count }

    private func expect(_ expected: CatalogTagError, _ context: String = "", file: StaticString = #filePath,
                        line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(context): expected \(expected)", file: file, line: line)
        } catch let error as CatalogTagError {
            XCTAssertEqual(error, expected, context, file: file, line: line)
        } catch {
            XCTFail("\(context): unexpected \(error)", file: file, line: line)
        }
    }

    // MARK: - A mixed catalog

    func testACatalogForEveryoneListsFreeAndPaidRecordings() async throws {
        let h = harness()
        try await publish(h, recording("rec-a", CatalogFixtures.hashA, "Free take", free))
        try await publish(h, recording("rec-b", CatalogFixtures.hashB, "Paid take", paid))
        let attribute = await storedAttribute(h)
        XCTAssertEqual(attribute, officialFQN)
        for seal in h.sealer.envelopeSeals {
            XCTAssertEqual(try CatalogFixtures.attributes(of: seal.ztdf), [officialFQN], "the envelope never carries the pair")
        }
        let metadata = try await metadataAttributes(h)
        XCTAssertEqual(metadata, ["rec-a": [officialFQN], "rec-b": [officialFQN, purchaseFQN]],
                       "a paid entry's title is sealed for paying viewers alone")
        XCTAssertEqual(h.prompts.count, 2)

        // A removal keeps the attribute, whichever is left.
        try await h.service.remove(contentID: "rec-a")
        let afterRemoval = await storedAttribute(h)
        XCTAssertEqual(afterRemoval, officialFQN)
    }

    func testACampaignsPaidRecordingCarriesItsTiersInACatalogForEveryone() async throws {
        let h = harness(campaign: CatalogFixtures.campaignID)
        try await publish(h, recording("rec-a", CatalogFixtures.hashA, "Tiered take", paidTier))
        try await publish(h, recording("rec-b", CatalogFixtures.hashB, "Free take", free))
        let attribute = await storedAttribute(h)
        XCTAssertEqual(attribute, officialFQN)
        let metadata = try await metadataAttributes(h)
        XCTAssertEqual(metadata, ["rec-a": [officialFQN, campaignFQN, goldFQN], "rec-b": [officialFQN]])
    }

    func testAPaidRecordingIsListedInTheUsualAudiencesCatalogToo() async throws {
        // The creator turned the choice off again: a paid recording carries what the catalog is sealed for.
        let h = harness(everyone: false)
        try await publish(h, recording("rec-a", CatalogFixtures.hashA, "Paid take", paid))
        let attribute = await storedAttribute(h)
        XCTAssertEqual(attribute, purchaseFQN)
        await expect(.recordingLacksPurchaseAttribute(title: "Free take"), "a free one doesn't") {
            try await self.publish(h, self.recording("rec-b", CatalogFixtures.hashB, "Free take", self.free))
        }
        let patreon = harness(everyone: false, campaign: CatalogFixtures.campaignID)
        try await publish(patreon, recording("rec-a", CatalogFixtures.hashA, "Tiered take", paidTier))
        let campaigns = await storedAttribute(patreon)
        XCTAssertEqual(campaigns, campaignFQN)
        await expect(.recordingLacksCampaign(title: "Paid take")) {
            try await self.publish(patreon, self.recording("rec-b", CatalogFixtures.hashB, "Paid take", self.paid))
        }
    }

    // MARK: - Refusals

    func testARecordingProtectedBeforeIsRefusedByItsOwnError() async throws {
        let before: [(String, Data)] = [
            ("Bought take", CatalogFixtures.purchaseManifest), ("Tiered take", CatalogFixtures.recordingManifest),
            ("Owner take", CatalogFixtures.creatorManifest),
        ]
        for (title, manifest) in before {
            let h = harness()
            await expect(.recordingPredatesEveryoneCatalog(title: title), title) {
                try await self.publish(h, self.recording("rec-a", CatalogFixtures.hashA, title, manifest))
            }
            XCTAssertEqual(h.prompts.count, 0, title)
            let sent = await puts(h)
            XCTAssertEqual(sent, 0, title)
            // Without free or paid to pick, the refusal of a recording that lacks the attribute.
            let off = harness(paid: false)
            await expect(.recordingLacksEveryoneAttribute(title: title), title) {
                try await self.publish(off, self.recording("rec-a", CatalogFixtures.hashA, title, manifest))
            }
        }
    }

    func testEachRefusalIsItsOwnPublishError() {
        let errors: [(CatalogTagError, IrohPublishError, String)] = [
            (.recordingPredatesEveryoneCatalog(title: "Old take"), .recordingPredatesEveryoneCatalog(title: "Old take"),
             "recordingPredatesEveryoneCatalog(listed: false)"),
            (.recordingPredatesEveryoneCatalog(title: "First take", listed: true),
             .recordingPredatesEveryoneCatalog(title: "First take", listed: true),
             "recordingPredatesEveryoneCatalog(listed: true)"),
            (.recordingPredatesEveryoneCatalog(title: "First take", listed: true, joinsAsPaid: true),
             .recordingPredatesEveryoneCatalog(title: "First take", listed: true, joinsAsPaid: true),
             "recordingPredatesEveryoneCatalog(listed: true, joinsAsPaid)"),
            (.catalogOpenToEveryone, .catalogOpenToEveryone, "catalogOpenToEveryone"),
        ]
        for (refusal, expected, line) in errors {
            XCTAssertEqual(IrohPublishError(catalogError: refusal), expected)
            // A title never reaches a log.
            XCTAssertEqual("\(refusal)", line)
            XCTAssertEqual("\(expected)", line)
        }
    }

    // MARK: - Opening a listed catalog to everyone

    private var bought: Data { CatalogFixtures.purchaseManifest }

    /// A catalog on the node, sealed for subscribers, that lists "First take" and "Second take" as they were protected
    /// before the creator chose everyone on Arkavo.
    private func subscribersCatalog(paid: Bool = true) async throws -> Harness {
        let h = harness(paid: paid)
        try await seed(h, [recording("rec-a", CatalogFixtures.hashA, "First take", bought),
                           recording("rec-b", CatalogFixtures.hashB, "Second take", bought)], attribute: purchaseFQN)
        return h
    }

    /// The payload hash each stored entry lists, by contentID.
    private func payloads(_ h: Harness) async throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try await stored(h).entries.map { ($0.contentID, $0.payloadHash) })
    }

    private static func hash(_ digit: Character) -> String { String(repeating: digit, count: 64) }

    func testAListedCatalogOpensToEveryoneOnceEveryRecordingCarriesTheOfficialAttribute() async throws {
        let h = try await subscribersCatalog()
        // The first paid one takes its earlier entry's place. The other is still for subscribers, and so is the catalog.
        try await publish(h, recording("rec-a", Self.hash("1"), "First take", paid))
        let meanwhile = await storedAttribute(h)
        XCTAssertEqual(meanwhile, purchaseFQN)
        let mixed = try await metadataAttributes(h)
        XCTAssertEqual(mixed, ["rec-a": [officialFQN, purchaseFQN], "rec-b": [purchaseFQN]])

        // The last one opens it, here as free.
        try await publish(h, recording("rec-b", Self.hash("2"), "Second take", free))
        let opened = await storedAttribute(h)
        XCTAssertEqual(opened, officialFQN)
        let after = try await metadataAttributes(h)
        XCTAssertEqual(after, ["rec-a": [officialFQN, purchaseFQN], "rec-b": [officialFQN]])
        let hashes = try await payloads(h)
        XCTAssertEqual(hashes, ["rec-a": Self.hash("1"), "rec-b": Self.hash("2")])
        XCTAssertEqual(h.prompts.count, 2)
        for seal in h.sealer.envelopeSeals {
            XCTAssertEqual(try CatalogFixtures.attributes(of: seal.ztdf).count, 1, "an envelope holds one attribute")
        }
        // From then on it is a catalog for everyone.
        try await publish(h, recording("rec-c", Self.hash("3"), "Third take", free))
        let later = await storedAttribute(h)
        XCTAssertEqual(later, officialFQN)
    }

    func testANewPaidRecordingJoinsAndAReplacedEntryCounts() async throws {
        let h = try await subscribersCatalog()
        try await publish(h, recording("rec-c", Self.hash("3"), "New take", paid))
        let joined = await storedAttribute(h)
        XCTAssertEqual(joined, purchaseFQN)
        let three = try await payloads(h)
        XCTAssertEqual(Set(three.keys), ["rec-a", "rec-b", "rec-c"], "nothing is taken down")

        // Entries the same update drops don't hold the switch back.
        try await publish(h, recording("rec-d", Self.hash("4"), "Both takes", paid), replacing: ["rec-a", "rec-b"])
        let opened = await storedAttribute(h)
        XCTAssertEqual(opened, officialFQN)
        let left = try await payloads(h)
        XCTAssertEqual(Set(left.keys), ["rec-c", "rec-d"])
    }

    func testACampaignsCatalogOpensTheSameWay() async throws {
        let h = harness(campaign: CatalogFixtures.campaignID)
        try await seed(h, [recording("rec-a", CatalogFixtures.hashA, "First take", CatalogFixtures.recordingManifest),
                           recording("rec-b", CatalogFixtures.hashB, "Second take", CatalogFixtures.recordingManifest)],
                       attribute: campaignFQN)
        try await publish(h, recording("rec-a", Self.hash("1"), "First take", paidTier))
        let meanwhile = await storedAttribute(h)
        XCTAssertEqual(meanwhile, campaignFQN)
        try await publish(h, recording("rec-b", Self.hash("2"), "Second take", paidTier))
        let opened = await storedAttribute(h)
        XCTAssertEqual(opened, officialFQN)
    }

    func testWhatWouldHoldTheSwitchBackIsRefusedAndNothingIsSent() async throws {
        let h = try await subscribersCatalog()
        let before = await h.stub.currentEnvelope
        // A free one doesn't carry what the catalog is sealed for, so the listed one that holds the switch back is named.
        await expect(.recordingPredatesEveryoneCatalog(title: "Second take", listed: true, joinsAsPaid: true), "free too early") {
            try await self.publish(h, self.recording("rec-a", Self.hash("1"), "First take", self.free))
        }
        let sealedForTheFree = h.sealer.metadataSeals.count
        // One protected before is refused by its own name, though the catalog as it is sealed would take it, and before
        // its title is sealed.
        await expect(.recordingPredatesEveryoneCatalog(title: "Old take"), "not protected again") {
            try await self.publish(h, self.recording("rec-c", Self.hash("3"), "Old take", self.bought))
        }
        XCTAssertEqual(h.sealer.metadataSeals.count, sealedForTheFree)
        XCTAssertEqual(h.prompts.count, 0)
        let sent = await puts(h)
        XCTAssertEqual(sent, 0)
        let after = await h.stub.currentEnvelope
        XCTAssertEqual(after, before)
    }

    func testAPaidRecordingOfAnotherAudienceOpensNothing() async throws {
        // Published for subscribers, then a Patreon campaign came: a tiered recording doesn't carry the purchase attribute.
        let linked = harness(campaign: CatalogFixtures.campaignID)
        try await seed(linked, [recording("rec-a", CatalogFixtures.hashA, "First take", bought)], attribute: purchaseFQN)
        await expect(.recordingPredatesEveryoneCatalog(title: "First take", listed: true)) {
            try await self.publish(linked, self.recording("rec-b", Self.hash("2"), "Tiered take", self.paidTier))
        }
        // A catalog for the creator alone is never kept: no recording carries that value beside the official one.
        let own = harness()
        try await seed(own, [recording("rec-a", CatalogFixtures.hashA, "First take", CatalogFixtures.creatorManifest)],
                       attribute: CatalogFixtures.creatorFQN)
        let both = CatalogFixtures.recordingManifest(attributes: [officialFQN, CatalogFixtures.creatorFQN])
        await expect(.recordingPredatesEveryoneCatalog(title: "First take", listed: true)) {
            try await self.publish(own, self.recording("rec-b", Self.hash("2"), "Odd take", both))
        }
        // Without the purchase attribute no listing is sealed for it, this one included.
        let without = harness(purchase: false)
        try await seed(without, [recording("rec-a", CatalogFixtures.hashA, "First take", bought)], attribute: purchaseFQN)
        await expect(.recordingPredatesEveryoneCatalog(title: "First take", listed: true)) {
            try await self.publish(without, self.recording("rec-b", Self.hash("2"), "Paid take", self.paid))
        }
        XCTAssertEqual(linked.prompts.count + own.prompts.count + without.prompts.count, 0)
        // The campaign can't be told now: once a sign-in tells it, paid is still the way.
        let unknown = harness(state: .unknown)
        try await seed(unknown, [recording("rec-a", CatalogFixtures.hashA, "First take", bought)], attribute: purchaseFQN)
        await expect(.recordingPredatesEveryoneCatalog(title: "First take", listed: true, joinsAsPaid: true)) {
            try await self.publish(unknown, self.recording("rec-b", Self.hash("2"), "Free take", self.free))
        }
    }

    func testARemovalKeepsTheAttributeAndTheNextListingOpensTheCatalog() async throws {
        let h = try await subscribersCatalog()
        try await publish(h, recording("rec-a", Self.hash("1"), "First take", paid))
        try await h.service.remove(contentID: "rec-b")
        let left = await storedAttribute(h)
        XCTAssertEqual(left, purchaseFQN, "a removal never changes who can open the catalog")
        try await publish(h, recording("rec-c", Self.hash("3"), "Third take", free))
        let opened = await storedAttribute(h)
        XCTAssertEqual(opened, officialFQN)
        let listed = try await payloads(h)
        XCTAssertEqual(Set(listed.keys), ["rec-a", "rec-c"])
    }

    func testAKeptListingUnderTheEarlierAttributeCommitsWithItsOneSignature() async throws {
        let publication = CatalogFixtures.publication("rec-a", hash: Self.hash("1"), title: "First take", manifest: paid)
        let h = try await subscribersCatalog()
        let prepared = try await h.service.prepare(.list(publication), beforeSigning: { _ in })
        XCTAssertEqual(h.prompts.count, 1)
        try await h.service.commit(prepared)
        XCTAssertEqual(h.prompts.count, 1, "the envelope isn't sealed for everyone, and was prepared for that choice")
        let attribute = await storedAttribute(h)
        XCTAssertEqual(attribute, purchaseFQN)

        // What the envelope keeps is what it is sealed for, though the creator chose everyone.
        for (allowed, isAllowed) in [([.purchase], true), ([.everyone], false)] as [(Set<CatalogAudience.Kind>, Bool)] {
            let held = try await subscribersCatalog()
            let seals = held.sealer.seals.count
            do {
                let update = try await held.service.prepare(.list(publication), for: TestTokens.sub, requiredStoredAudience: nil,
                                                            requiredNewAudience: allowed, beforeSigning: { _ in })
                XCTAssertTrue(isAllowed)
                XCTAssertEqual(update.audience?.kind, .purchase)
            } catch {
                XCTAssertEqual(error as? CatalogTagError, .newAudienceMismatch(.purchase))
                XCTAssertFalse(isAllowed)
                XCTAssertEqual(held.sealer.seals.count, seals, "nothing sealed, its metadata neither")
            }
        }

        // Turned off before the commit: the envelope is sealed for the audience of now.
        let off = try await subscribersCatalog()
        let kept = try await off.service.prepare(.list(publication), beforeSigning: { _ in })
        off.everyone.isOn = false
        try await off.service.commit(kept)
        XCTAssertEqual(off.prompts.count, 1)
        let usual = await storedAttribute(off)
        XCTAssertEqual(usual, purchaseFQN)

        // Turned on after a listing for subscribers was prepared: it is judged again for everyone.
        let on = try await subscribersCatalog()
        on.everyone.isOn = false
        let earlier = try await on.service.prepare(
            .list(CatalogFixtures.publication("rec-c", hash: Self.hash("3"), title: "Old take", manifest: bought)),
            beforeSigning: { _ in })
        on.everyone.isOn = true
        await expect(.recordingPredatesEveryoneCatalog(title: "Old take")) { try await on.service.commit(earlier) }
        let sent = await puts(on)
        XCTAssertEqual(sent, 0)

        // The campaign came between: neither the one it was prepared for nor the one it is sealed for.
        let linked = try await subscribersCatalog()
        let stale = try await linked.service.prepare(.list(publication), beforeSigning: { _ in })
        linked.everyone.isOn = false
        linked.credentials.campaign = CatalogFixtures.campaignID
        await expect(.recordingLacksCampaign(title: "First take")) { try await linked.service.commit(stale) }
    }

    func testAnotherDevicesListingIsMergedUnderTheAttributeItsRecordingsNeed() async throws {
        // Prepared as the listing that opens the catalog; another device then listed one protected before.
        let h = harness()
        try await seed(h, [recording("rec-a", CatalogFixtures.hashA, "First take", bought)], attribute: purchaseFQN)
        let prepared = try await h.service.prepare(
            .list(CatalogFixtures.publication("rec-a", hash: Self.hash("1"), title: "First take", manifest: paid)),
            beforeSigning: { _ in })
        try await seed(h, seq: 3, [recording("rec-a", CatalogFixtures.hashA, "First take", bought),
                                   recording("rec-b", CatalogFixtures.hashB, "Second take", bought)], attribute: purchaseFQN)
        try await h.service.commit(prepared)
        let attribute = await storedAttribute(h)
        XCTAssertEqual(attribute, purchaseFQN)
        let left = try await payloads(h)
        XCTAssertEqual(left, ["rec-a": Self.hash("1"), "rec-b": CatalogFixtures.hashB])
    }

    func testWithTheChoiceOffAgainPaidStaysAndFreeIsRefused() async throws {
        let h = harness()
        try await seed(h, [recording("rec-a", CatalogFixtures.hashA, "First take", paid),
                           recording("rec-b", CatalogFixtures.hashB, "Second take", free)], attribute: officialFQN)
        h.everyone.turnOff()
        await expect(.recordingLacksPurchaseAttribute(title: "Second take", listed: true), "the free one is named") {
            try await self.publish(h, self.recording("rec-c", Self.hash("3"), "Third take", self.bought))
        }
        try await publish(h, recording("rec-b", Self.hash("2"), "Second take", bought))
        let attribute = await storedAttribute(h)
        XCTAssertEqual(attribute, purchaseFQN)
        let metadata = try await metadataAttributes(h)
        XCTAssertEqual(metadata, ["rec-a": [officialFQN, purchaseFQN], "rec-b": [purchaseFQN]])
    }

    func testWithoutFreeOrPaidAListedCatalogIsRefusedByTheCheck() async throws {
        let h = try await subscribersCatalog(paid: false)
        for (title, manifest) in [("Free take", free), ("Paid take", paid)] {
            await expect(.recordingLacksEveryoneAttribute(title: "First take", listed: true), title) {
                try await self.publish(h, self.recording("rec-c", Self.hash("3"), title, manifest))
            }
        }
        // Refused by the check, and not ahead of it.
        await expect(.recordingLacksEveryoneAttribute(title: "First take", listed: true)) {
            try await self.publish(h, self.recording("rec-c", Self.hash("3"), "Old take", self.bought))
        }
        XCTAssertEqual(h.sealer.metadataSeals.count, 3)
        XCTAssertEqual(h.prompts.count, 0)
        let sent = await puts(h)
        XCTAssertEqual(sent, 0)
    }

    func testACatalogMeantToBeFreeOpensThroughPaidWithNothingRemoved() async throws {
        let h = try await subscribersCatalog()
        for (contentID, title, other) in [("rec-a", "First take", "Second take"), ("rec-b", "Second take", "First take")] {
            await expect(.recordingPredatesEveryoneCatalog(title: other, listed: true, joinsAsPaid: true), title) {
                try await self.publish(h, self.recording(contentID, Self.hash("9"), title, self.free))
            }
        }
        XCTAssertEqual(h.prompts.count, 0)
        // Each as paid, as the refusal says, and the catalog opens with the last.
        try await publish(h, recording("rec-a", Self.hash("1"), "First take", paid))
        try await publish(h, recording("rec-b", Self.hash("2"), "Second take", paid))
        let opened = await storedAttribute(h)
        XCTAssertEqual(opened, officialFQN)
        // Then the ones meant for everyone, as free. The catalog lists both all along.
        try await publish(h, recording("rec-a", Self.hash("3"), "First take", free))
        try await publish(h, recording("rec-b", Self.hash("4"), "Second take", free))
        let attribute = await storedAttribute(h)
        XCTAssertEqual(attribute, officialFQN)
        let metadata = try await metadataAttributes(h)
        XCTAssertEqual(metadata, ["rec-a": [officialFQN], "rec-b": [officialFQN]])
    }

    /// The only listed recording, protected again and updated, opens the catalog at once, as paid or as free, and then
    /// goes from the one to the other: the protected archive has a new policy id each time and takes the earlier
    /// entry's place.
    func testACatalogOfOneRecordingOpensWithItsUpdate() async throws {
        let paidFQNs = [officialFQN, purchaseFQN], freeFQNs = [officialFQN]
        for (first, second) in [((paid, paidFQNs), (free, freeFQNs)), ((free, freeFQNs), (paid, paidFQNs))] {
            let h = harness()
            try await seed(h, [recording("rec-a", CatalogFixtures.hashA, "First take", bought)], attribute: purchaseFQN)
            try await publish(h, recording("rec-b", Self.hash("1"), "First take", first.0), replacing: ["rec-a"])
            let opened = await storedAttribute(h)
            XCTAssertEqual(opened, officialFQN)
            let listed = try await metadataAttributes(h)
            XCTAssertEqual(listed, ["rec-b": first.1])

            try await publish(h, recording("rec-c", Self.hash("2"), "First take", second.0), replacing: ["rec-b"])
            let still = await storedAttribute(h)
            XCTAssertEqual(still, officialFQN)
            let changed = try await metadataAttributes(h)
            XCTAssertEqual(changed, ["rec-c": second.1])
            XCTAssertEqual(h.prompts.count, 2)
        }
    }

    func testPublishingAListedRecordingOpensACatalogNothingHoldsBack() async throws {
        let h = try await subscribersCatalog()
        let first = recording("rec-a", Self.hash("1"), "First take", paid)
        try await publish(h, first)
        // Another one still lacks the official attribute: the same payload again changes nothing.
        try await publish(h, first)
        XCTAssertEqual(h.prompts.count, 1)
        try await h.service.remove(contentID: "rec-b")
        XCTAssertEqual(h.prompts.count, 2)
        let before = try await stored(h)

        // Nothing listed holds the catalog back now, and the next publish opens it, though its payload is listed.
        try await publish(h, first)
        let opened = await storedAttribute(h)
        XCTAssertEqual(opened, officialFQN)
        XCTAssertEqual(h.prompts.count, 3)
        let after = try await stored(h)
        XCTAssertEqual(after.entries, before.entries, "the same entry, at its version, with its metadata as it was")
        let sent = await puts(h)
        try await publish(h, first)
        XCTAssertEqual(h.prompts.count, 3, "open, the same payload changes nothing again")
        let sentAfter = await puts(h)
        XCTAssertEqual(sentAfter, sent)

        // A payload listed under another contentID resolves to that entry, and opens the catalog the same way.
        let policyID = "0c0d0e0f-0000-4000-8000-00000000000c"
        let manifest = CatalogFixtures.recordingManifest(attributes: [officialFQN, purchaseFQN], policyID: policyID)
        let linked = harness()
        try await seed(linked, [recording("rec-a", CatalogFixtures.hashA, "First take", manifest)], attribute: purchaseFQN)
        let listing = try await linked.service.upsert(
            CatalogFixtures.publication(policyID, hash: CatalogFixtures.hashA, title: "First take", manifest: manifest))
        XCTAssertEqual(listing, CatalogListingResult(contentID: "rec-a"))
        let linkedAttribute = await storedAttribute(linked)
        XCTAssertEqual(linkedAttribute, officialFQN)

        // Without the choice, and without free or paid to pick, the same payload changes nothing.
        for (label, other) in [("no choice", harness(everyone: false)), ("no free or paid", harness(paid: false))] {
            try await seed(other, [first], attribute: purchaseFQN)
            try await publish(other, first)
            XCTAssertEqual(other.prompts.count, 0, label)
            let attribute = await storedAttribute(other)
            XCTAssertEqual(attribute, purchaseFQN, label)
        }
    }

    func testADeviceWithoutTheChoiceNeverNarrowsAnOpenCatalog() async throws {
        let open = [recording("rec-a", CatalogFixtures.hashA, "First take", paid)]
        let h = harness(everyone: false)
        try await seed(h, open, attribute: officialFQN)
        for manifest in [bought, paid, free] {
            await expect(.catalogOpenToEveryone) {
                try await self.publish(h, self.recording("rec-b", Self.hash("2"), "New take", manifest))
            }
        }
        await expect(.catalogOpenToEveryone, "an update of the only one, too") {
            try await self.publish(h, self.recording("rec-a", Self.hash("1"), "First take", self.bought))
        }
        XCTAssertEqual(h.prompts.count, 0)
        XCTAssertTrue(h.sealer.seals.isEmpty)
        let sent = await puts(h)
        XCTAssertEqual(sent, 0)

        // The creator turned it off on this device: that is the choice, and the paid ones stay listed.
        h.everyone.turnOff()
        try await publish(h, recording("rec-b", Self.hash("2"), "New take", bought))
        let narrowed = await storedAttribute(h)
        XCTAssertEqual(narrowed, purchaseFQN)

        // An emptied catalog takes the audience of the next listing: the account's own.
        let emptied = harness(everyone: false)
        try await seed(emptied, [], attribute: officialFQN)
        try await publish(emptied, recording("rec-b", Self.hash("2"), "New take", bought))
        let usual = await storedAttribute(emptied)
        XCTAssertEqual(usual, purchaseFQN)

        // Without free or paid to pick, a listing seals for the audience of this device.
        let off = harness(everyone: false, paid: false)
        try await seed(off, open, attribute: officialFQN)
        try await publish(off, recording("rec-b", Self.hash("2"), "New take", bought))
        let before = await storedAttribute(off)
        XCTAssertEqual(before, purchaseFQN)
    }

    func testAFreshDeviceOfAPermittedAccountClosesAnOpenCatalogInOneStep() async throws {
        let open = [recording("rec-a", CatalogFixtures.hashA, "First take", paid)]
        let next = recording("rec-b", Self.hash("2"), "New take", paid)
        let platform = Platform(.permitted)
        let device = freshDevice(platform)
        let h = harness(device: device)
        try await seed(h, open, attribute: officialFQN)
        await expect(.catalogOpenToEveryone) { try await self.publish(h, next) }
        XCTAssertTrue(h.sealer.seals.isEmpty)
        // The choice is offered, and waits for the creator's answer.
        let offered = await device.isOffered(sub: sub)
        XCTAssertTrue(offered)
        XCTAssertTrue(device.isUndecided(sub: sub))

        let questions = platform.questions
        device.setChosen(false, sub: sub)
        XCTAssertTrue(device.isTurnedOff(sub: sub))
        XCTAssertFalse(device.isUndecided(sub: sub))
        try await publish(h, next)
        let closed = await storedAttribute(h)
        XCTAssertEqual(closed, purchaseFQN)
        let listed = try await payloads(h)
        XCTAssertEqual(listed.count, 2, "the paid ones stay listed")
        XCTAssertEqual(platform.questions, questions, "the creator's word needs no answer")

        // The other answer keeps it open.
        let keeps = freshDevice(platform)
        let kept = harness(device: keeps)
        try await seed(kept, open, attribute: officialFQN)
        keeps.setChosen(true, sub: sub)
        try await publish(kept, next)
        let stays = await storedAttribute(kept)
        XCTAssertEqual(stays, officialFQN)
    }

    func testAFreshDeviceOfADeniedAccountListsForItsOwnAudience() async throws {
        let platform = Platform(.denied)
        for (campaign, manifest, audience) in [(nil, paid, purchaseFQN),
                                               (CatalogFixtures.campaignID, paidTier, campaignFQN)] as [(String?, Data, String)] {
            let device = freshDevice(platform)
            let offered = await device.isOffered(sub: sub)
            XCTAssertFalse(offered)
            let h = harness(campaign: campaign, device: device)
            try await seed(h, [recording("rec-a", CatalogFixtures.hashA, "First take", manifest)], attribute: officialFQN)
            try await publish(h, recording("rec-b", Self.hash("2"), "New take", manifest))
            let attribute = await storedAttribute(h)
            XCTAssertEqual(attribute, audience)
            XCTAssertTrue(device.isUndecided(sub: sub), "nothing is chosen for the creator")
        }
        // A free one can't be listed for the account's own viewers: it is named.
        let mixed = harness(device: freshDevice(platform))
        try await seed(mixed, [recording("rec-a", CatalogFixtures.hashA, "First take", free)], attribute: officialFQN)
        await expect(.recordingLacksPurchaseAttribute(title: "First take", listed: true)) {
            try await self.publish(mixed, self.recording("rec-b", Self.hash("2"), "New take", self.paid))
        }
        let sent = await puts(mixed)
        XCTAssertEqual(sent, 0)
    }

    func testAFreshDeviceWithoutAnAnswerNeverClosesAnOpenCatalog() async throws {
        let platform = Platform(.noAnswer)
        let device = freshDevice(platform)
        let h = harness(device: device)
        try await seed(h, [recording("rec-a", CatalogFixtures.hashA, "First take", paid)], attribute: officialFQN)
        let next = recording("rec-b", Self.hash("2"), "New take", paid)
        await expect(.everyoneUnchecked) { try await self.publish(h, next) }
        XCTAssertTrue(h.sealer.seals.isEmpty)
        XCTAssertEqual(h.prompts.count, 0)
        let sent = await puts(h)
        XCTAssertEqual(sent, 0)

        // A denial kept for the offer is not one to close a catalog on: the platform is asked again, and permits it.
        platform.answer = .denied
        let offered = await device.isOffered(sub: sub)
        XCTAssertFalse(offered)
        platform.answer = .permitted
        await expect(.catalogOpenToEveryone) { try await self.publish(h, next) }
        // The choice is offered from then on, with no other question.
        let questions = platform.questions
        let offeredNow = await device.isOffered(sub: sub)
        XCTAssertTrue(offeredNow)
        XCTAssertEqual(platform.questions, questions)
    }

    func testAFreshDeviceAsksOnlyWhenAListingWouldCloseAnOpenCatalog() async throws {
        let platform = Platform(.noAnswer)
        let first = recording("rec-a", CatalogFixtures.hashA, "First take", paid)
        let next = recording("rec-b", Self.hash("2"), "New take", paid)
        // Not over a catalog of its own audience, an emptied one, or the payload already listed; nor for a removal.
        for (listed, attribute, item) in [([first], purchaseFQN, next), ([], officialFQN, next), ([first], officialFQN, first)] {
            let h = harness(device: freshDevice(platform))
            try await seed(h, listed, attribute: attribute)
            try await publish(h, item)
        }
        let removes = harness(device: freshDevice(platform))
        try await seed(removes, [first], attribute: officialFQN)
        try await removes.service.remove(contentID: "rec-a")
        // And never without free or paid to pick.
        let off = harness(paid: false, device: freshDevice(platform, remembers: false))
        try await seed(off, [first], attribute: officialFQN)
        try await publish(off, next)
        let attribute = await storedAttribute(off)
        XCTAssertEqual(attribute, purchaseFQN)
        XCTAssertEqual(platform.questions, 0)
    }

    func testTurningTheChoiceOffIsRememberedOnlyWhenAskedTo() {
        let permission = EveryoneAudiencePermission { _ in .permitted }
        let defaults = ThrowawayDefaults.make(for: self)
        let choice = CatalogAudienceChoice(storage: .userDefaults(defaults), key: TestKeys.everyone, permission: permission,
                                           isEnabled: true, remembersTurnedOff: true)
        XCTAssertFalse(choice.isTurnedOff(sub: sub), "never made is not turned off")
        XCTAssertTrue(choice.isUndecided(sub: sub))
        choice.setChosen(false, sub: sub)
        XCTAssertTrue(choice.isTurnedOff(sub: sub), "said on this device, though nothing was on")
        XCTAssertFalse(choice.isUndecided(sub: sub))
        XCTAssertTrue(choice.isUndecided(sub: TestTokens.owner), "for that account alone")
        choice.setChosen(true, sub: sub)
        XCTAssertFalse(choice.isUndecided(sub: sub))
        choice.setChosen(true, sub: TestTokens.owner)
        XCTAssertFalse(choice.isTurnedOff(sub: sub))
        choice.setChosen(false, sub: sub)
        XCTAssertTrue(choice.isTurnedOff(sub: sub))
        XCTAssertFalse(choice.isChosen(sub: sub))
        XCTAssertTrue(choice.isChosen(sub: TestTokens.owner), "another account keeps its own")
        choice.setChosen(false, sub: TestTokens.owner)
        XCTAssertTrue(choice.isTurnedOff(sub: sub), "and leaves this one's")
        choice.setChosen(true, sub: sub)
        XCTAssertFalse(choice.isTurnedOff(sub: sub))
        choice.setChosen(false, sub: sub)
        CatalogAudienceChoice.forget(sub: sub, in: .userDefaults(defaults), key: TestKeys.everyone)
        XCTAssertFalse(choice.isTurnedOff(sub: sub), "a deleted account leaves nothing")
        XCTAssertTrue(choice.isUndecided(sub: sub))
        defaults.set([sub: 0], forKey: TestKeys.everyone)
        XCTAssertFalse(choice.isTurnedOff(sub: sub), "only a stored Boolean false is")

        let before = ThrowawayDefaults.make(for: self)
        let off = CatalogAudienceChoice(storage: .userDefaults(before), key: TestKeys.everyone, permission: permission, isEnabled: true)
        off.setChosen(false, sub: sub)
        XCTAssertNil(before.object(forKey: TestKeys.everyone), "nothing is written")
        XCTAssertFalse(off.isUndecided(sub: sub), "not remembering, it can't tell")
        off.setChosen(true, sub: sub)
        off.setChosen(false, sub: sub)
        XCTAssertFalse(off.isTurnedOff(sub: sub))
        XCTAssertEqual(before.dictionary(forKey: TestKeys.everyone)?.count, 0, "nothing is stored")
    }

    func testTakingContentDownAsksNothingBeforeAndAfterTheSwitch() async throws {
        let listed = [recording("rec-a", CatalogFixtures.hashA, "First take", paid)]
        for (attribute, second) in [(purchaseFQN, bought), (officialFQN, free)] {
            for clears in [false, true] {
                let h = harness()
                try await seed(h, listed + [recording("rec-b", CatalogFixtures.hashB, "Second take", second)],
                               attribute: attribute)
                h.everyone.forbid()
                if clears {
                    let cleared = try await h.service.removeAll()
                    XCTAssertTrue(cleared)
                } else {
                    try await h.service.remove(contentID: "rec-b")
                }
                let kept = await storedAttribute(h)
                XCTAssertEqual(kept, attribute, "it never changes who can open the catalog")
                let left = try await payloads(h)
                XCTAssertEqual(left, clears ? [:] : ["rec-a": CatalogFixtures.hashA])
            }
        }
        // Nor on a device without the choice, whose listings an open catalog refuses.
        let elsewhere = harness(everyone: false)
        try await seed(elsewhere, listed, attribute: officialFQN)
        elsewhere.everyone.forbid()
        try await elsewhere.service.remove(contentID: "rec-a")
        let kept = await storedAttribute(elsewhere)
        XCTAssertEqual(kept, officialFQN)
    }

    func testWithoutThePermitNothingIsSealedOrSentWhileACatalogIsOpened() async throws {
        for (refusal, expected) in [(EveryoneAudienceRefusal.notPermitted, CatalogTagError.everyoneNotPermitted),
                                    (.unanswered, .everyoneUnchecked)] {
            let h = try await subscribersCatalog()
            let next = recording("rec-a", Self.hash("1"), "First take", paid)
            let prepared = try await h.service.prepare(
                .list(CatalogFixtures.publication(next.contentID, hash: next.hash, title: next.title, manifest: next.manifest)),
                beforeSigning: { _ in })
            let sealed = h.sealer.seals.count
            h.everyone.refusal = refusal
            for manifest in [paid, free, bought] {
                await expect(expected) {
                    try await self.publish(h, self.recording("rec-b", Self.hash("2"), "Second take", manifest))
                }
            }
            await expect(expected, "a kept listing isn't sent either") { try await h.service.commit(prepared) }
            XCTAssertEqual(h.sealer.seals.count, sealed)
            XCTAssertEqual(h.prompts.count, 1, "only the prepare before")
            let sent = await puts(h)
            XCTAssertEqual(sent, 0)
            // With the permit back the kept one goes, under the attribute it was sealed for.
            h.everyone.refusal = nil
            try await h.service.commit(prepared)
            XCTAssertEqual(h.prompts.count, 1)
            let attribute = await storedAttribute(h)
            XCTAssertEqual(attribute, purchaseFQN)
        }
    }

    // MARK: - From the policy to the catalog

    /// A recording manifest whose policy is `policy`, as the packager writes it.
    private func manifest(policy: Data) throws -> Data {
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: free) as? [String: Any])
        var information = try XCTUnwrap(manifest["encryptionInformation"] as? [String: Any])
        information["policy"] = policy.base64EncodedString()
        manifest["encryptionInformation"] = information
        return try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func testWhatThePolicyNamesIsWhatThePublishedMetadataIsSealedUnder() async throws {
        let silverFQN = "https://patreon.arkavo.com/attr/campaign-tier/value/\(CatalogFixtures.campaignID)_silver"
        let prefix = "https://example.com/attr/shows/value/"
        let marks = ContentMarkingScheme(attributePrefixes: [prefix]) { checked in
            ContentMarking(attributeFQNs: checked.flaggedInOrder.map { prefix + $0.rawValue })
        }
        let analyzer = StubSensitiveContentAnalyzer(findings: .success(SensitiveContentFindings(isSensitive: false, detected: [])))
        let audiences: [(campaign: String?, attributes: [String])] = [
            (nil, [officialFQN, purchaseFQN]), (nil, [officialFQN]),
            (CatalogFixtures.campaignID, [officialFQN, campaignFQN, silverFQN, goldFQN]),
            (CatalogFixtures.campaignID, [officialFQN]),
        ]
        for (campaign, audience) in audiences {
            XCTAssertTrue(CatalogAudience.permitsRecordingAudience(audience, account: sub, everyoneAudience: true,
                                                                   paidInEveryoneCatalog: true))
            for flagged in [false, true] {
                let classification = try await SafetyFilter.classify(
                    videoAt: GoldenMovies.plain,
                    declaration: ContentDeclaration(nudity: flagged, violence: flagged), analyzer: analyzer)
                for (scheme, marked) in [(ContentMarkingScheme.shipped, []),
                                         (marks, flagged ? [prefix + "nudity", prefix + "violence"] : [])] {
                    let recordingManifest = try manifest(policy: CatalogFixtures.packaged(TDFPolicyBuilder.policyJSON(
                        attributeFQNs: audience, classification: classification, scheme: scheme)))
                    let written = audience + marked
                    XCTAssertEqual(PolicyAttributes.read(manifestJSON: recordingManifest), written)
                    let h = harness(campaign: campaign, scheme: scheme)
                    try await publish(h, recording("rec-a", CatalogFixtures.hashA, "A take", recordingManifest))
                    let metadata = try await metadataAttributes(h)
                    XCTAssertEqual(metadata, ["rec-a": written])
                    let attribute = await storedAttribute(h)
                    XCTAssertEqual(attribute, officialFQN)
                }
            }
        }
    }

    // MARK: - Only free recordings

    func testFreeOrPaidChangesNothingOfACatalogThatListsOnlyFreeRecordings() async throws {
        var bodies: [Bool: [Data]] = [:]
        var policies: [Bool: [Data]] = [:]
        for paid in [false, true] {
            let h = harness(paid: paid)
            let manifest = CatalogFixtures.recordingManifest(attributes: [officialFQN],
                                                             policyID: "0c0d0e0f-0000-4000-8000-00000000000c")
            try await publish(h, recording("rec-a", CatalogFixtures.hashA, "First take", manifest))
            try await publish(h, recording("rec-b", CatalogFixtures.hashB, "Second take", manifest))
            // What is sealed, and under which policy, byte for byte: the envelopes' documents name entries whose
            // metadata is sealed with a fresh key, so their metadata is compared by what it holds.
            bodies[paid] = h.sealer.metadataSeals.map(\.plaintext)
            policies[paid] = h.sealer.seals.map(\.policy.body)
            XCTAssertEqual(h.sealer.envelopeSeals.count, 2)
            let document = try XCTUnwrap(JSONSerialization.jsonObject(
                with: try XCTUnwrap(h.sealer.envelopeSeals.last).plaintext) as? [String: Any])
            XCTAssertEqual(Set(document.keys), ["schema", "owner", "entries"])
            for entry in try XCTUnwrap(document["entries"] as? [[String: Any]]) {
                XCTAssertEqual(Set(entry.keys), ["contentID", "version", "payloadHash", "payloadSize", "metadata"])
            }
        }
        XCTAssertEqual(bodies[false], bodies[true])
        XCTAssertEqual(policies[false], policies[true])
        XCTAssertEqual(policies[false]?.count, 4)
    }
}

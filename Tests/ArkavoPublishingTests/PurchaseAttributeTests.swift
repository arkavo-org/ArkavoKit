import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// The purchase attribute: with `usesPurchaseAttribute`, an account whose token names no Patreon campaign protects and
/// seals its catalog for `https://arkavo.net/attr/purchase/value/<account id>` in place of the creator's own attribute,
/// so the creator's subscribers can watch. Every test passes it in, so both ways stay pinned. The catalog cycle runs
/// against the stub node, a passkey that signs real assertions and a sealer that writes real ZTDFs, so
/// `CatalogPublicationCheck` judges every envelope. No network.
@MainActor
final class PurchaseAttributeTests: XCTestCase {
    private let sub = CatalogFixtures.sub
    private var purchaseFQN: String { "https://arkavo.net/attr/purchase/value/\(sub)" }
    private var creatorFQN: String { "https://arkavo.net/attr/creator/value/\(sub)" }
    /// 2026-10-19T01:02:03Z.
    private nonisolated static let now = Date(timeIntervalSince1970: 1_792_371_723)
    private static let validToken = TestTokens.token(sub: TestTokens.sub, exp: 1_792_371_723 + 3600)

    // MARK: - The rule

    func testWithoutItAnAccountWithNoCampaignHasTheCreatorsOwnAttribute() {
        XCTAssertEqual(CatalogAudience.resolve(campaignID: nil, subject: sub, usesPurchaseAttribute: false),
                       .creator(attribute: creatorFQN))
        XCTAssertEqual(CatalogAudience.resolve(campaignID: nil, subject: sub),
                       CatalogAudience.resolve(campaignID: nil, subject: sub, usesPurchaseAttribute: false), "off is the default")
    }

    func testWithNoCampaignTheAudienceIsThePurchaseAttributeOfTheAccount() {
        XCTAssertEqual(CatalogAudience.resolve(campaignID: nil, subject: sub, usesPurchaseAttribute: true),
                       .purchase(attribute: purchaseFQN))
        XCTAssertEqual(CatalogAudience.purchase(attribute: purchaseFQN).attribute, purchaseFQN)
        XCTAssertEqual(CatalogAudience.purchaseAttribute(subject: sub), CatalogEnvelope.purchaseAttribute(subject: sub),
                       "built by the catalog format, never by hand")
        XCTAssertTrue(CatalogEnvelope.isEnvelopeAttribute(purchaseFQN, owner: sub))
        XCTAssertNotEqual(CatalogAudience.purchase(attribute: purchaseFQN), .creator(attribute: purchaseFQN), "its own kind")

        // The same `sub` rule as the creator's own attribute: a bare lowercase account UUID, used as it is.
        for subject in ["arkavo:\(sub)", sub.uppercased(), " \(sub)", "creator-1", "", String(sub.dropLast())] {
            XCTAssertNil(CatalogAudience.purchaseAttribute(subject: subject), subject)
            XCTAssertNil(CatalogAudience.resolve(campaignID: nil, subject: subject, usesPurchaseAttribute: true), subject)
        }
        XCTAssertNil(CatalogAudience.purchaseAttribute(subject: nil))
        XCTAssertNil(CatalogAudience.resolve(campaignID: nil, subject: nil, usesPurchaseAttribute: true), "signed out")
    }

    func testACampaignDecidesAloneEitherWay() {
        for purchase in [false, true] {
            XCTAssertEqual(CatalogAudience.resolve(campaignID: "1234567", subject: sub, usesPurchaseAttribute: purchase),
                           .campaign(id: "1234567"), "\(purchase)")
            XCTAssertEqual(CatalogAudience.resolve(campaignID: "1234567", subject: nil, usesPurchaseAttribute: purchase),
                           .campaign(id: "1234567"), "\(purchase)")
            // A campaign id that is no number is no audience: neither attribute of the account stands in.
            for campaign in ["", "abc", "12a", "-1", "1 2", "\u{0661}\u{0662}"] {
                XCTAssertNil(CatalogAudience.resolve(campaignID: campaign, subject: sub, usesPurchaseAttribute: purchase),
                             "\(campaign), \(purchase)")
            }
        }
    }

    func testThePurchaseAttributeIsItsOwnKind() {
        XCTAssertTrue(CatalogAudience.isPurchaseAttribute(purchaseFQN))
        XCTAssertFalse(CatalogAudience.isCreatorAttribute(purchaseFQN), "never read as only its creator's")
        XCTAssertFalse(CatalogAudience.isPurchaseAttribute(creatorFQN))
        XCTAssertFalse(CatalogAudience.isPurchaseAttribute("https://arkavo.net/attr/purchase/value/"))
        XCTAssertFalse(CatalogAudience.isPurchaseAttribute("https://patreon.arkavo.com/attr/campaign/value/1234567"))
        XCTAssertFalse(CatalogAudience.isPurchaseAttribute("https://patreon.arkavo.com/attr/campaign-tier/value/1234567_gold"))
        XCTAssertFalse(CatalogAudience.isPurchaseAttribute(TestServices.publishEntitlement))
    }

    // MARK: - The policy

    func testAPurchasePolicyCarriesThatOneAudienceAttribute() async throws {
        let analyzer = StubSensitiveContentAnalyzer(findings: .success(SensitiveContentFindings(isSensitive: false, detected: [])))
        let classification = try await SafetyFilter.classify(
            videoAt: GoldenMovies.plain, declaration: ContentDeclaration(nudity: true, violence: false),
            analyzer: analyzer)
        let uuid = try XCTUnwrap(UUID(uuidString: "0A0B0C0D-0000-4000-8000-00000000000B"))
        let policy = String(
            decoding: try TDFPolicyBuilder.policyJSON(attributeFQNs: [purchaseFQN], classification: classification,
                                                      scheme: Self.marks, uuid: uuid),
            as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        XCTAssertEqual(
            policy,
            #"{"body":{"dataAttributes":[{"attribute":"\#(purchaseFQN)"},{"attribute":"\#(Self.shows)nudity"}],"dissem":[]},"uuid":"0a0b0c0d-0000-4000-8000-00000000000b"}"#)
    }

    /// Marks a recording's content with attributes, which name nobody.
    private static let shows = "https://example.com/attr/shows/value/"
    private static let marks = ContentMarkingScheme(attributePrefixes: [shows]) { checked in
        ContentMarking(attributeFQNs: checked.flaggedInOrder.map { "https://example.com/attr/shows/value/\($0.rawValue)" })
    }

    // MARK: - The catalog

    private final class PromptCount: @unchecked Sendable {
        private let lock = NSLock()
        private var prompts = 0

        var count: Int { lock.withLock { prompts } }
        func note() { lock.withLock { prompts += 1 } }
    }

    private struct Harness {
        let service: CatalogTagService
        let stub: CatalogStub
        let sealer: TestCatalogSealer
        let manifests: CatalogManifestDirectory
        let credentials: Credentials
        let prompts: PromptCount
    }

    /// A service for an account whose kept manifests are `kept` under `hashA` and `hashB`.
    /// - Parameter state: What the token says about the account's campaign, in place of what `campaign` gives.
    private func harness(usesPurchaseAttribute: Bool = true, campaign: String? = nil, state: PatreonCampaignState? = nil,
                         kept: Data = CatalogFixtures.purchaseManifest, scheme: ContentMarkingScheme = .shipped) throws -> Harness {
        let defaults = ThrowawayDefaults.make(for: self)
        let manifests = CatalogFixtures.manifestStore(for: self)
        for hash in [CatalogFixtures.hashA, CatalogFixtures.hashB] { try manifests.store(kept, for: hash) }
        let stub = CatalogStub(sub: sub)
        let sealer = TestCatalogSealer()
        let credentials = Credentials(token: Self.validToken, sub: sub, campaign: campaign)
        let prompts = PromptCount()
        let service = Self.makeService(stub: stub, defaults: defaults, credentials: credentials, sealer: sealer,
                                       manifests: manifests, prompts: prompts, usesPurchaseAttribute: usesPurchaseAttribute,
                                       state: state, scheme: scheme)
        return Harness(service: service, stub: stub, sealer: sealer, manifests: manifests, credentials: credentials,
                       prompts: prompts)
    }

    /// Built outside the main actor, so the injected closures are not tied to the test's isolation.
    private nonisolated static func makeService(
        stub: CatalogStub, defaults: UserDefaults, credentials: Credentials, sealer: TestCatalogSealer,
        manifests: CatalogManifestDirectory, prompts: PromptCount, usesPurchaseAttribute: Bool,
        state: PatreonCampaignState?, scheme: ContentMarkingScheme
    ) -> CatalogTagService {
        let stateProvider: (@Sendable (_ sub: String?) async -> PatreonCampaignState)? = state.map { state in { @Sendable _ in state } }
        return CatalogTagService.test(
            stub: stub,
            assertion: { challenge, allowed in
                prompts.note()
                return try await CatalogFixtures.signingPasskey(challenge, allowed)
            },
            storage: .userDefaults(defaults), tokenProvider: { credentials.token }, subProvider: { credentials.sub },
            campaignProvider: { credentials.campaign }, campaignStateProvider: stateProvider,
            usesPurchaseAttribute: usesPurchaseAttribute, sealer: sealer, manifests: manifests, scheme: scheme,
            now: { now })
    }

    private func publication(_ contentID: String, hash: String = CatalogFixtures.hashA, title: String = "Studio session",
                             manifest: Data = CatalogFixtures.purchaseManifest) -> CatalogPublication {
        CatalogFixtures.publication(contentID, hash: hash, title: title, manifest: manifest)
    }

    private func expect(_ expected: CatalogTagError, _ context: String = "", file: StaticString = #filePath,
                        line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(context): expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CatalogTagError, expected, context, file: file, line: line)
        }
    }

    /// Nothing was prompted and nothing was uploaded.
    private func assertNothingSigned(_ h: Harness, _ context: String = "", file: StaticString = #filePath,
                                     line: UInt = #line) async {
        XCTAssertEqual(h.prompts.count, 0, "\(context): prompted", file: file, line: line)
        let puts = await h.stub.requests.filter { $0.method == "PUT" }.count
        XCTAssertEqual(puts, 0, "\(context): uploaded", file: file, line: line)
    }

    /// The attribute of the last envelope the service sealed.
    private func lastEnvelopeAttributes(_ h: Harness) throws -> [String] {
        try CatalogFixtures.attributes(of: try XCTUnwrap(h.sealer.envelopeSeals.last).ztdf)
    }

    func testWithNoCampaignTheEnvelopeIsSealedForThePurchaseAttribute() async throws {
        XCTAssertEqual(CatalogFixtures.purchaseFQN, purchaseFQN)
        let h = try harness()

        // The first publish of an account with no catalog: the real `CatalogPublicationCheck` passes the sealed envelope.
        try await h.service.upsert(publication("rec-a"))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [purchaseFQN], "one attribute: not the creator's own, and nothing of Patreon's")
        let first = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(first.entries.map(\.contentID), ["rec-a"])
        let metadata = try await CatalogFixtures.metadata(of: first.entries[0])
        XCTAssertEqual(metadata.attributeFQNs, [purchaseFQN], "the listed recording carries the envelope's attribute")
        XCTAssertEqual(h.prompts.count, 1)

        // A second publish, a removal and removing all keep it.
        try await h.service.upsert(publication("rec-b", hash: CatalogFixtures.hashB))
        try await h.service.remove(contentID: "rec-a")
        let afterRemoval = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(afterRemoval.entries.map(\.contentID), ["rec-b"])
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        let afterClear = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertTrue(afterClear.entries.isEmpty)
        XCTAssertEqual(h.sealer.envelopeSeals.count, 4)
        for seal in h.sealer.envelopeSeals {
            XCTAssertEqual(try CatalogFixtures.attributes(of: seal.ztdf), [purchaseFQN])
        }
        let audience = try await h.service.audience()
        XCTAssertEqual(audience, .purchase(attribute: purchaseFQN))
    }

    func testARecordingForTheCreatorsOwnAttributeMustBeProtectedAgainBeforeItIsListed() async throws {
        let h = try harness()
        // Protected for the creator's own attribute, which a purchase catalog cannot list.
        await expect(.recordingLacksPurchaseAttribute(title: "Owner take")) {
            try await h.service.upsert(publication("rec-a", title: "Owner take", manifest: CatalogFixtures.creatorManifest))
        }
        // A recording protected for Patreon tiers, published by an account whose token names no campaign.
        await expect(.recordingLacksPurchaseAttribute(title: "Tiered take")) {
            try await h.service.upsert(publication("rec-b", title: "Tiered take", manifest: CatalogFixtures.recordingManifest))
        }
        await assertNothingSigned(h)
        let stored = try await h.stub.currentCatalog()
        XCTAssertNil(stored, "nothing was published")
        XCTAssertTrue(h.sealer.envelopeSeals.allSatisfy { (try? CatalogFixtures.attributes(of: $0.ztdf)) == [purchaseFQN] },
                      "the creator's own attribute is never put on the envelope to make the listing fit")

        for listed in [false, true] {
            let refusal = CatalogTagError.recordingLacksPurchaseAttribute(title: "Owner take", listed: listed)
            let error = IrohPublishError(catalogError: refusal)
            XCTAssertEqual(error, .recordingLacksPurchaseAttribute(title: "Owner take", listed: listed))
            // A title never reaches a log.
            XCTAssertEqual("\(refusal)", "recordingLacksPurchaseAttribute(listed: \(listed))")
            XCTAssertEqual("\(error)", "recordingLacksPurchaseAttribute(listed: \(listed))")
        }

        // Protected again, it is listed.
        try await h.service.upsert(publication("rec-a", title: "Owner take"))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [purchaseFQN])
        let listed = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(listed.entries.map(\.contentID), ["rec-a"])
    }

    func testACatalogForTheCreatorsOwnAttributeIsRefusedAListingAndCanBeTakenDown() async throws {
        // Two recordings published under the creator's own attribute, before the account used the purchase attribute.
        let h = try harness(kept: CatalogFixtures.creatorManifest)
        let old = [
            try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA, title: "First take",
                                            manifest: CatalogFixtures.creatorManifest, attributeFQNs: [creatorFQN]),
            try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB, title: "Second take",
                                            manifest: CatalogFixtures.creatorManifest, attributeFQNs: [creatorFQN]),
        ]
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(old, attribute: creatorFQN))

        // A recording protected for the purchase attribute: the envelope would be sealed for it, which the listed
        // recordings lack. Refused before any prompt, naming the first of them as listed.
        let fresh = publication("rec-c", hash: CatalogFixtures.hashC, title: "New take")
        await expect(.recordingLacksPurchaseAttribute(title: "First take", listed: true), "publish") {
            try await h.service.upsert(fresh)
        }
        // Protecting one again and updating it is refused for the other: the catalog can't hold both.
        let reprotected = publication("rec-a", hash: CatalogFixtures.hashC, title: "First take")
        await expect(.recordingLacksPurchaseAttribute(title: "Second take", listed: true), "update") {
            try await h.service.upsert(reprotected)
        }
        await assertNothingSigned(h)
        let untouched = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(untouched.entries.map(\.contentID), ["rec-a", "rec-b"], "no entry is dropped")

        // A removal and removing all keep the attribute the envelope has: the creator's own.
        try await h.service.remove(contentID: "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [creatorFQN], "a removal never re-seals for another audience")
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [creatorFQN])
        let emptied = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertTrue(emptied.entries.isEmpty)

        // With nothing of the creator's own attribute listed, the next listing seals for the purchase attribute.
        try await h.service.upsert(fresh)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [purchaseFQN])
        let listed = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(listed.entries.map(\.contentID), ["rec-c"])
    }

    func testACampaignsCatalogIsTheSameEitherWay() async throws {
        for purchase in [false, true] {
            let h = try harness(usesPurchaseAttribute: purchase, campaign: CatalogFixtures.campaignID,
                                kept: CatalogFixtures.recordingManifest)
            let audience = try await h.service.audience()
            XCTAssertEqual(audience, .campaign(id: CatalogFixtures.campaignID), "\(purchase)")
            try await h.service.upsert(publication("rec-a", manifest: CatalogFixtures.recordingManifest))
            XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN], "\(purchase)")
            // A recording for the purchase attribute lacks the campaign, like any other that does.
            await expect(.recordingLacksCampaign(title: "Own take"), "\(purchase)") {
                try await h.service.upsert(publication("rec-b", hash: CatalogFixtures.hashB, title: "Own take"))
            }
            try await h.service.remove(contentID: "rec-a")
            XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN], "\(purchase)")
            XCTAssertEqual(h.prompts.count, 2, "\(purchase)")
        }
    }

    func testAnEnvelopesAttributeIsReadFromTheEnvelope() async throws {
        let own = try await CatalogFixtures.envelope([], attribute: purchaseFQN)
        XCTAssertEqual(CatalogTagService.envelopeAttribute(of: own, owner: sub), purchaseFQN)
        // Another account's purchase attribute is not this catalog's.
        let other = CatalogEnvelope.purchaseAttribute(subject: TestTokens.owner)
        let foreign = try await CatalogFixtures.envelope([], attribute: other)
        XCTAssertNil(CatalogTagService.envelopeAttribute(of: foreign, owner: sub))

        // An account that doesn't use the purchase attribute still takes a catalog sealed for it down under that
        // attribute, and a listing is sealed for the creator's own attribute, which its recordings lack.
        let h = try harness(usesPurchaseAttribute: false)
        let entries = [
            try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA, title: "First take",
                                            manifest: CatalogFixtures.purchaseManifest, attributeFQNs: [purchaseFQN]),
            try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB, title: "Second take",
                                            manifest: CatalogFixtures.purchaseManifest, attributeFQNs: [purchaseFQN]),
        ]
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(entries, attribute: purchaseFQN))
        let own2 = publication("rec-c", hash: CatalogFixtures.hashC, title: "Own take", manifest: CatalogFixtures.creatorManifest)
        await expect(.recordingLacksCreatorAttribute(title: "First take", listed: true)) { try await h.service.upsert(own2) }
        await assertNothingSigned(h)
        let offAudience = try await h.service.audience()
        XCTAssertEqual(offAudience, .creator(attribute: creatorFQN), "a listing is for the creator's own attribute")
        try await h.service.remove(contentID: "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [purchaseFQN], "a removal keeps the envelope's attribute either way")
        let afterRemoval = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(afterRemoval.entries.map(\.contentID), ["rec-b"])
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [purchaseFQN], "and so does removing all")
        let emptied = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertTrue(emptied.entries.isEmpty)

        // Emptied, the catalog takes the creator's own recording under the creator's own attribute.
        try await h.service.upsert(own2)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [creatorFQN])
    }

    func testWithoutItNothingGivesAPurchaseValue() {
        // The owner's purchase attribute is an envelope attribute as the creator's own is, so `isEnvelopeAttribute` alone
        // doesn't say which kind a value is. The creator's own attribute is never a purchase value, for any subject.
        XCTAssertTrue(CatalogEnvelope.isEnvelopeAttribute(purchaseFQN, owner: sub))
        let subjects: [String?] = [
            sub, nil, "", "arkavo:\(sub)", sub.uppercased(), " \(sub)", "creator-1", String(sub.dropLast()),
            // A subject with a path or another prefix in it is no account id.
            "../../purchase/value/\(sub)", "https://arkavo.net/attr/purchase/value/\(sub)",
        ]
        for subject in subjects {
            let label = subject ?? "nil"
            let own = CatalogAudience.creatorAttribute(subject: subject)
            XCTAssertEqual(own, subject == sub ? creatorFQN : nil, label)
            XCTAssertFalse(own.map(CatalogAudience.isPurchaseAttribute) ?? false, label)
            let bought = CatalogAudience.purchaseAttribute(subject: subject)
            XCTAssertEqual(bought, subject == sub ? purchaseFQN : nil, label)
            XCTAssertFalse(bought.map(CatalogAudience.isCreatorAttribute) ?? false, label)

            // Without it the audience is never the purchase attribute.
            for campaign in [nil, "1234567", "abc"] as [String?] {
                let audience = CatalogAudience.resolve(campaignID: campaign, subject: subject, usesPurchaseAttribute: false)
                if case .purchase = audience { XCTFail("\(label), \(campaign ?? "nil"): a purchase audience") }
                XCTAssertFalse(audience.map { CatalogAudience.isPurchaseAttribute($0.attribute) } ?? false, label)
                XCTAssertEqual(audience, CatalogAudience.resolve(campaignID: campaign, subject: subject), label)
            }
        }
    }

    // MARK: - A Patreon campaign that can't be told

    func testACampaignStateIsItsCampaignOrPositivelyNone() {
        XCTAssertEqual(PatreonCampaignState(campaignID: nil), PatreonCampaignState.noCampaign)
        XCTAssertEqual(PatreonCampaignState(campaignID: "3"), .campaign("3"))
        XCTAssertEqual(PatreonCampaignState.campaign("3").campaignID, "3")
        XCTAssertNil(PatreonCampaignState.noCampaign.campaignID)
        XCTAssertNil(PatreonCampaignState.unknown.campaignID)
    }

    func testWhenTheCampaignIsUnknownTheAudienceIsNeverThePurchaseAttribute() {
        for purchase in [false, true] {
            XCTAssertEqual(CatalogAudience.resolve(campaign: .unknown, subject: sub, usesPurchaseAttribute: purchase),
                           .creator(attribute: creatorFQN), "\(purchase): held by the creator alone")
        }
        XCTAssertEqual(CatalogAudience.resolve(campaign: PatreonCampaignState.noCampaign, subject: sub, usesPurchaseAttribute: true),
                       .purchase(attribute: purchaseFQN))
        XCTAssertEqual(CatalogAudience.resolve(campaign: .campaign(CatalogFixtures.campaignID), subject: sub,
                                               usesPurchaseAttribute: true),
                       .campaign(id: CatalogFixtures.campaignID))
        XCTAssertNil(CatalogAudience.resolve(campaign: .campaign("abc"), subject: sub, usesPurchaseAttribute: true))
        XCTAssertEqual(CatalogAudience.resolve(campaign: .unknown, subject: sub, usesPurchaseAttribute: true, everyone: true),
                       .everyone(attribute: CatalogEnvelope.officialAttribute(subject: sub)))
        XCTAssertNil(CatalogAudience.resolve(campaign: .unknown, subject: sub.uppercased(), usesPurchaseAttribute: true))
    }

    func testWhenTheCampaignIsUnknownTheCatalogIsNeverSealedForSubscribersAndCanBeTakenDown() async throws {
        let h = try harness(state: .unknown)
        let audience = try await h.service.audience()
        XCTAssertEqual(audience, .creator(attribute: creatorFQN), "never the purchase attribute")
        // A listing of a recording for subscribers is refused before any prompt.
        await expect(.recordingLacksCreatorAttribute(title: "Studio session")) {
            try await h.service.upsert(self.publication("rec-a"))
        }
        await assertNothingSigned(h)

        // A catalog already sealed for subscribers is still taken down, under the attribute it has.
        let entries = [
            try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA, title: "First take",
                                            manifest: CatalogFixtures.purchaseManifest, attributeFQNs: [purchaseFQN]),
            try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB, title: "Second take",
                                            manifest: CatalogFixtures.purchaseManifest, attributeFQNs: [purchaseFQN]),
        ]
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(entries, attribute: purchaseFQN))
        try await h.service.remove(contentID: "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [purchaseFQN])
        let afterRemoval = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(afterRemoval.entries.map(\.contentID), ["rec-b"])
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)

        // A positive "no campaign" is the purchase attribute.
        let none = try harness(state: PatreonCampaignState.noCampaign)
        let noneAudience = try await none.service.audience()
        XCTAssertEqual(noneAudience, .purchase(attribute: purchaseFQN))
    }

    // MARK: - The guards

    func testARecordingIsProtectedForThePurchaseAttributeOfItsAccountAndNoOther() {
        let other = TestTokens.owner
        let theirs = CatalogEnvelope.purchaseAttribute(subject: other)
        let official = CatalogEnvelope.officialAttribute(subject: sub)
        let campaign = CatalogFixtures.campaignFQN
        let tier = "https://patreon.arkavo.com/attr/campaign-tier/value/\(CatalogFixtures.campaignID)_gold"
        for everyone in [false, true] {
            // The account's own value, alone.
            XCTAssertTrue(CatalogAudience.permitsRecordingAudience([purchaseFQN], account: sub, everyoneAudience: everyone))
            XCTAssertTrue(CatalogAudience.permitsRecordingAudience([creatorFQN], account: sub, everyoneAudience: everyone))
            // Another account's, an id in another spelling, two account values, and one beside a Patreon value.
            for refused in [[theirs], ["https://arkavo.net/attr/purchase/value/\(sub.uppercased())"],
                            ["https://arkavo.net/attr/purchase/value/\(sub) "], ["https://arkavo.net/attr/purchase/value/"],
                            [CatalogEnvelope.creatorAttributePrefix], [purchaseFQN, creatorFQN],
                            [purchaseFQN, purchaseFQN], [purchaseFQN, campaign], [campaign, tier, purchaseFQN],
                            [purchaseFQN, official], [purchaseFQN, theirs], []] {
                XCTAssertFalse(CatalogAudience.permitsRecordingAudience(refused, account: sub, everyoneAudience: everyone),
                               "\(refused), \(everyone)")
            }
            // For another account, this account's value is refused too.
            XCTAssertFalse(CatalogAudience.permitsRecordingAudience([purchaseFQN], account: other, everyoneAudience: everyone))
            XCTAssertTrue(CatalogAudience.permitsRecordingAudience([theirs], account: other, everyoneAudience: everyone))
            // A campaign and its tier, with no value of the account, are a Patreon audience.
            XCTAssertTrue(CatalogAudience.permitsRecordingAudience([campaign, tier], account: sub, everyoneAudience: everyone))
        }
        // An official value only while the everyone audience is on.
        XCTAssertFalse(CatalogAudience.permitsRecordingAudience([official], account: sub, everyoneAudience: false))
        XCTAssertTrue(CatalogAudience.permitsRecordingAudience([official], account: sub, everyoneAudience: true))
    }

    func testACatalogIsSealedForThePurchaseAttributeOfItsOwnerAndNoOther() {
        let other = TestTokens.owner
        for everyone in [false, true] {
            XCTAssertTrue(CatalogAudience.permitsEnvelopeAttribute(purchaseFQN, owner: sub, everyoneAudience: everyone))
            XCTAssertTrue(CatalogAudience.permitsEnvelopeAttribute(creatorFQN, owner: sub, everyoneAudience: everyone))
            XCTAssertTrue(CatalogAudience.permitsEnvelopeAttribute(CatalogFixtures.campaignFQN, owner: sub,
                                                                   everyoneAudience: everyone))
            for refused in [CatalogEnvelope.purchaseAttribute(subject: other),
                            "https://arkavo.net/attr/purchase/value/\(sub.uppercased())",
                            "https://arkavo.net/attr/purchase/value/", purchaseFQN + "/x",
                            "https://patreon.arkavo.com/attr/campaign/value/abc"] {
                XCTAssertFalse(CatalogAudience.permitsEnvelopeAttribute(refused, owner: sub, everyoneAudience: everyone),
                               "\(refused), \(everyone)")
            }
            XCTAssertFalse(CatalogAudience.permitsEnvelopeAttribute(purchaseFQN, owner: other, everyoneAudience: everyone))
        }
        let official = CatalogEnvelope.officialAttribute(subject: sub)
        XCTAssertFalse(CatalogAudience.permitsEnvelopeAttribute(official, owner: sub, everyoneAudience: false))
        XCTAssertTrue(CatalogAudience.permitsEnvelopeAttribute(official, owner: sub, everyoneAudience: true))
    }

    func testARecordingForAnotherAccountsPurchaseAttributeIsNeverListed() async throws {
        let theirs = CatalogEnvelope.purchaseAttribute(subject: TestTokens.owner)
        let h = try harness(scheme: Self.marks)
        let foreign = publication("rec-a", title: "Their take",
                                  manifest: CatalogFixtures.recordingManifest(attributes: [theirs]))
        await expect(.recordingLacksPurchaseAttribute(title: "Their take"), "another account's purchase value") {
            try await h.service.upsert(foreign)
        }
        await assertNothingSigned(h)
        // The account's own value with its content markings is listed.
        let own = publication("rec-a", title: "Own take", manifest: CatalogFixtures.recordingManifest(
            attributes: [purchaseFQN, Self.shows + "nudity"]))
        try await h.service.upsert(own)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [purchaseFQN])
    }
}

import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// Who a recording and the catalog that lists it are for: a Patreon campaign's tiers, or the creator's own account when
/// the token names no campaign. One rule decides it for the recording's policy and for the catalog's envelope.
final class CatalogAudienceTests: XCTestCase {
    private let sub = TestTokens.sub
    private var creatorFQN: String { "https://arkavo.net/attr/creator/value/\(sub)" }

    func testACampaignDecidesAloneAndNoCampaignIsTheCreatorsOwnAttribute() {
        XCTAssertEqual(CatalogAudience.resolve(campaignID: "1234567", subject: sub), .campaign(id: "1234567"))
        XCTAssertEqual(CatalogAudience.campaign(id: "1234567").attribute,
                       "https://patreon.arkavo.com/attr/campaign/value/1234567")
        // The campaign wins whatever the subject is: the envelope then never names the creator's attribute.
        XCTAssertEqual(CatalogAudience.resolve(campaignID: "1234567", subject: nil), .campaign(id: "1234567"))

        XCTAssertEqual(CatalogAudience.resolve(campaignID: nil, subject: sub), .creator(attribute: creatorFQN))
        XCTAssertEqual(CatalogAudience.creator(attribute: creatorFQN).attribute, creatorFQN)
        XCTAssertEqual(CatalogAudience.creatorAttribute(subject: sub), CatalogEnvelope.creatorAttribute(subject: sub),
                       "built by ArkavoKit, never by hand")
    }

    func testABadCampaignIDOrSubjectIsNoAudienceNeverAFallback() {
        // A malformed campaign id is not "no Patreon": the creator's own attribute is not used for it.
        for campaign in ["", "abc", "12a", "-1", "1 2", "\u{0661}\u{0662}"] {
            XCTAssertNil(CatalogAudience.resolve(campaignID: campaign, subject: sub), campaign)
        }
        // The creator value is the bare lowercase account UUID; anything else is no audience.
        for subject in ["arkavo:\(sub)", sub.uppercased(), " \(sub)", "creator-1", "", String(sub.dropLast())] {
            XCTAssertNil(CatalogAudience.creatorAttribute(subject: subject), subject)
            XCTAssertNil(CatalogAudience.resolve(campaignID: nil, subject: subject), subject)
        }
        XCTAssertNil(CatalogAudience.creatorAttribute(subject: nil))
        XCTAssertNil(CatalogAudience.resolve(campaignID: nil, subject: nil), "signed out")
    }

    func testTheCreatorAttributeIsRecognisedByItsPrefix() {
        XCTAssertTrue(CatalogAudience.isCreatorAttribute(creatorFQN))
        XCTAssertFalse(CatalogAudience.isCreatorAttribute("https://arkavo.net/attr/creator/value/"))
        XCTAssertFalse(CatalogAudience.isCreatorAttribute("https://patreon.arkavo.com/attr/campaign/value/1234567"))
        XCTAssertFalse(CatalogAudience.isCreatorAttribute(TestServices.publishEntitlement))
    }

    // MARK: - The policy

    func testACreatorOnlyPolicyCarriesThatOneAudienceAttribute() async throws {
        let uuid = try XCTUnwrap(UUID(uuidString: "3F1C9E2A-7B4D-4E8F-9A21-5C6D7E8F9A0B"))
        let clean = try await SafetyFilter.classify(
            videoAt: GoldenMovies.plain, declaration: ContentDeclaration(nudity: false, violence: false),
            analyzer: StubSensitiveContentAnalyzer(findings: .success(SensitiveContentFindings(isSensitive: false, detected: []))))
        let policy = try TDFPolicyBuilder.policyJSON(attributeFQNs: [creatorFQN], classification: clean, uuid: uuid)
        let manifest = CatalogFixtures.recordingManifest(attributes: [creatorFQN])
        XCTAssertEqual(PolicyAttributes.read(manifestJSON: Data(#"{"encryptionInformation":{"policy":"\#(policy.base64EncodedString())"}}"#.utf8)), [creatorFQN], "nothing of Patreon's beside it")
        // The recording's manifest then carries the attribute the catalog's envelope is sealed under.
        XCTAssertEqual(try RecordingPolicy(manifestJSON: manifest, scheme: .shipped).attributeFQNs, [creatorFQN])
        XCTAssertEqual(CatalogAudience.resolve(campaignID: nil, subject: sub)?.attribute, creatorFQN)
    }
}

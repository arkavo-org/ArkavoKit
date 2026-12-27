import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// Free or paid in a catalog for everyone, as `CatalogAudience` checks a recording's audience: a free recording carries
/// the account's official attribute alone, and a paid one carries it beside the paid audience. While the choice between
/// them is off, an official value stands alone.
final class FreeOrPaidCatalogTests: XCTestCase {
    private let sub = CatalogFixtures.sub
    private var officialFQN: String { CatalogEnvelope.officialAttribute(subject: sub) }
    private var purchaseFQN: String { CatalogEnvelope.purchaseAttribute(subject: sub) }
    private var creatorFQN: String { CatalogEnvelope.creatorAttribute(subject: sub) }
    private let campaignFQN = CatalogFixtures.campaignFQN
    private var goldFQN: String { tierFQN("gold") }
    private var silverFQN: String { tierFQN("silver") }

    private func tierFQN(_ slug: String, campaign: String = CatalogFixtures.campaignID) -> String {
        "https://patreon.arkavo.com/attr/campaign-tier/value/\(campaign)_\(slug)"
    }

    // MARK: - The check on a recording's audience

    private func permits(_ fqns: [String], account: String? = nil, everyone: Bool = true, paid: Bool = true) -> Bool {
        CatalogAudience.permitsRecordingAudience(fqns, account: account ?? sub, everyoneAudience: everyone,
                                                 paidInEveryoneCatalog: paid)
    }

    func testAPaidRecordingCarriesTheOfficialAttributeAndThePaidAudience() {
        XCTAssertTrue(permits([officialFQN]), "free")
        XCTAssertTrue(permits([officialFQN, purchaseFQN]), "paid, no campaign")
        XCTAssertTrue(permits([officialFQN, campaignFQN, goldFQN]), "paid, one tier")
        XCTAssertTrue(permits([officialFQN, campaignFQN, silverFQN, goldFQN]), "paid, a tier and up")
        XCTAssertTrue(permits([officialFQN, campaignFQN, tierFQN("tier-10")]), "a tier named by its id")

        // The account's usual audiences are permitted too: a creator can stop publishing for everyone.
        XCTAssertTrue(permits([purchaseFQN]))
        XCTAssertTrue(permits([creatorFQN]))
        XCTAssertTrue(permits([campaignFQN, goldFQN]))
    }

    /// Every other mix an account's own value could be part of.
    private var refusedMixes: [(String, [String])] {
        let other = TestTokens.owner
        let theirOfficial = CatalogEnvelope.officialAttribute(subject: other)
        let theirPurchase = CatalogEnvelope.purchaseAttribute(subject: other)
        return [
            ("official beside the creator's own", [officialFQN, creatorFQN]),
            ("official, purchase and the creator's own", [officialFQN, purchaseFQN, creatorFQN]),
            ("purchase beside a campaign and a tier", [officialFQN, purchaseFQN, campaignFQN, goldFQN]),
            ("purchase beside a campaign", [officialFQN, purchaseFQN, campaignFQN]),
            ("the creator's own beside a campaign and a tier", [officialFQN, creatorFQN, campaignFQN, goldFQN]),
            ("a tier with no campaign", [officialFQN, goldFQN]),
            ("a campaign with no tier", [officialFQN, campaignFQN]),
            ("a tier of another campaign", [officialFQN, campaignFQN, tierFQN("gold", campaign: "999")]),
            ("a tier of a campaign whose id starts the same",
             [officialFQN, campaignFQN, tierFQN("gold", campaign: CatalogFixtures.campaignID + "1")]),
            ("one tier of the campaign and one of another", [officialFQN, campaignFQN, goldFQN, tierFQN("gold", campaign: "999")]),
            ("two campaigns", [officialFQN, campaignFQN, "https://patreon.arkavo.com/attr/campaign/value/999", goldFQN]),
            ("a campaign id that is no number",
             [officialFQN, "https://patreon.arkavo.com/attr/campaign/value/abc", tierFQN("gold", campaign: "abc")]),
            ("a tier with an empty slug", [officialFQN, campaignFQN, tierFQN("")]),
            ("a tier in another spelling", [officialFQN, campaignFQN, tierFQN("Gold")]),
            ("the same tier twice", [officialFQN, campaignFQN, goldFQN, goldFQN]),
            ("the same campaign twice", [officialFQN, campaignFQN, campaignFQN, goldFQN]),
            ("official twice", [officialFQN, officialFQN]),
            ("official twice beside purchase", [officialFQN, officialFQN, purchaseFQN]),
            ("purchase twice", [officialFQN, purchaseFQN, purchaseFQN]),
            ("a value of no known kind", [officialFQN, purchaseFQN, "https://example.com/attr/a/value/b"]),
            ("a value of no known kind beside a tier", [officialFQN, campaignFQN, goldFQN, "https://example.com/attr/a/value/b"]),
            ("only a value of no known kind", [officialFQN, "https://example.com/attr/a/value/b"]),
            ("purchase beside the creator's own, with no official value", [purchaseFQN, creatorFQN]),
            ("purchase beside a tier, with no official value", [purchaseFQN, campaignFQN, goldFQN]),
            ("another account's official value", [theirOfficial]),
            ("another account's official value beside this purchase value", [theirOfficial, purchaseFQN]),
            ("another account's purchase value", [officialFQN, theirPurchase]),
            ("another account's official value beside a campaign", [theirOfficial, campaignFQN, goldFQN]),
            ("both of another account", [theirOfficial, theirPurchase]),
            ("another account's official value beside this pair", [officialFQN, purchaseFQN, theirOfficial]),
            ("the purchase value in another spelling",
             [officialFQN, CatalogEnvelope.purchaseAttributePrefix + sub.uppercased()]),
            ("the purchase value with a space", [officialFQN, purchaseFQN + " "]),
            ("the official value in another spelling",
             [CatalogEnvelope.officialAttributePrefix + sub.uppercased(), purchaseFQN]),
            ("the purchase prefix with no id", [officialFQN, CatalogEnvelope.purchaseAttributePrefix]),
            ("nothing", []),
        ]
    }

    func testEveryOtherMixIsRefused() {
        for (label, fqns) in refusedMixes {
            XCTAssertFalse(permits(fqns), label)
            XCTAssertFalse(permits(fqns.reversed()), "\(label), in the other order")
        }
        // The pairs are the account's own alone.
        let other = TestTokens.owner
        for fqns in [[officialFQN], [officialFQN, purchaseFQN], [officialFQN, campaignFQN, goldFQN]] {
            XCTAssertFalse(permits(fqns, account: other), "\(fqns)")
            for spelling in [sub.uppercased(), "arkavo:\(sub)", "\(sub) ", ""] {
                XCTAssertFalse(permits(fqns, account: spelling), "\(fqns), \(spelling)")
            }
        }
    }

    func testWithoutFreeOrPaidAnOfficialValueStandsAlone() {
        let pairs = [[officialFQN, purchaseFQN], [officialFQN, campaignFQN, goldFQN]]
        for fqns in pairs {
            XCTAssertFalse(permits(fqns, paid: false), "\(fqns)")
            XCTAssertFalse(permits(fqns, everyone: false), "\(fqns): never without a catalog for everyone")
            XCTAssertFalse(CatalogAudience.permitsRecordingAudience(fqns, account: sub, everyoneAudience: true),
                           "\(fqns): off is the default")
        }
        for (label, fqns) in refusedMixes {
            XCTAssertFalse(permits(fqns, paid: false), label)
            XCTAssertFalse(permits(fqns, everyone: false), label)
        }
        for paid in [false, true] {
            XCTAssertTrue(permits([officialFQN], paid: paid))
            XCTAssertFalse(permits([officialFQN], everyone: false, paid: paid))
        }
    }
}

import ArkavoCatalog
import Foundation

/// What the session token says about the signed-in account's Patreon campaign, for choosing its audience. Reading it is
/// the app's: only `.noCampaign` lets a catalog be sealed for the account's purchase attribute, so an app that can't
/// tell says `.unknown`.
public enum PatreonCampaignState: Sendable, Equatable {
    /// The account has this campaign.
    case campaign(String)
    /// The account has no campaign.
    case noCampaign
    /// It can't be told.
    case unknown

    /// The state of an account whose campaign is `campaignID`, or that has none.
    public init(campaignID: String?) {
        self = campaignID.map(PatreonCampaignState.campaign) ?? .noCampaign
    }

    public var campaignID: String? {
        if case .campaign(let id) = self { return id }
        return nil
    }
}

/// The one attribute an account's catalog envelope is sealed under, which every recording it lists carries: the
/// account's official attribute when the creator chose everyone on Arkavo for the catalog, else the Patreon campaign's,
/// or one for the account itself when it has no campaign: the purchase attribute, or the creator's own. The envelope
/// never carries two. Nor does a recording, because the platform requires every attribute definition a policy names,
/// except a paid one in a catalog for everyone, which is for the viewers who meet both on purpose.
///
/// The app picks none of their viewers. The platform decides who holds an attribute, and which accounts may publish
/// under their official attribute; `EveryoneAudiencePermission` is where an app asks it.
public enum CatalogAudience: Equatable, Sendable {
    /// `officialAttribute(subject:)` of the account: the catalog the creator chose to open to everyone signed in
    /// to Arkavo.
    case everyone(attribute: String)
    /// `https://patreon.arkavo.com/attr/campaign/value/<id>`; `id` is ASCII digits.
    case campaign(id: String)
    /// `CatalogEnvelope.creatorAttribute(subject:)` of the account, already checked by `creatorAttribute(subject:)`.
    case creator(attribute: String)
    /// `CatalogEnvelope.purchaseAttribute(subject:)` of the account, already checked by `purchaseAttribute(subject:)`.
    case purchase(attribute: String)

    /// The audience without its attribute, for `requiredNewAudience`.
    public enum Kind: Hashable, Sendable, CaseIterable {
        case everyone, campaign, creator, purchase
    }

    public var kind: Kind {
        switch self {
        case .everyone: .everyone
        case .campaign: .campaign
        case .creator: .creator
        case .purchase: .purchase
        }
    }

    /// The attribute the envelope carries. A fixed URL prefix and digits or a lowercase UUID, so it needs no JSON
    /// escaping.
    public var attribute: String {
        switch self {
        case .campaign(let id): CatalogEnvelope.campaignAttribute(campaignID: id)
        case .everyone(let attribute), .creator(let attribute), .purchase(let attribute): attribute
        }
    }

    /// The audience an envelope sealed under `attribute` has; nil for any other attribute. The caller has checked it
    /// with `CatalogEnvelope.isEnvelopeAttribute` for the catalog's owner.
    init?(attribute: String) {
        if Self.isOfficialAttribute(attribute) {
            self = .everyone(attribute: attribute)
        } else if Self.isPurchaseAttribute(attribute) {
            self = .purchase(attribute: attribute)
        } else if Self.isCreatorAttribute(attribute) {
            self = .creator(attribute: attribute)
        } else if attribute.hasPrefix(CatalogEnvelope.campaignAttributePrefix),
                  case let id = String(attribute.dropFirst(CatalogEnvelope.campaignAttributePrefix.count)),
                  Self.isCampaignID(id) {
            self = .campaign(id: id)
        } else {
            return nil
        }
    }

    /// The audience of the account a token describes. The creator's choice of everyone on Arkavo comes first: it is the
    /// account's official attribute whatever campaign the token names, and no audience when `subject` can have none,
    /// never the campaign's or the account's own. Without that choice a campaign id decides alone: a numeric one is the
    /// campaign, and any other is no audience, never the account's own. Without a campaign id it is the creator's own
    /// attribute, or with `usesPurchaseAttribute` the purchase attribute, when `subject` can have one.
    ///
    /// - Parameter usesPurchaseAttribute: It changes nothing for a token that names a campaign.
    /// - Parameter everyone: `CatalogAudienceChoice.isEveryone(sub:)` for the account, read by the caller.
    public static func resolve(campaignID: String?, subject: String?, usesPurchaseAttribute: Bool = false,
                               everyone: Bool = false) -> CatalogAudience? {
        if everyone { return officialAttribute(subject: subject).map(CatalogAudience.everyone) }
        if let campaignID {
            return isCampaignID(campaignID) ? .campaign(id: campaignID) : nil
        }
        return usesPurchaseAttribute
            ? purchaseAttribute(subject: subject).map(CatalogAudience.purchase)
            : creatorAttribute(subject: subject).map(CatalogAudience.creator)
    }

    /// `resolve(campaignID:...)` of what the token says about the account's campaign. A campaign and a positive "no
    /// campaign" resolve as their id does. When it can't be told (`.unknown`) the purchase attribute is never chosen:
    /// the audience is the creator's own attribute, held by the creator alone. The choice of everyone on Arkavo
    /// outranks it, as it outranks a campaign.
    public static func resolve(campaign: PatreonCampaignState, subject: String?, usesPurchaseAttribute: Bool = false,
                               everyone: Bool = false) -> CatalogAudience? {
        switch campaign {
        case .campaign(let id):
            resolve(campaignID: id, subject: subject, usesPurchaseAttribute: usesPurchaseAttribute, everyone: everyone)
        case .noCampaign:
            resolve(campaignID: nil, subject: subject, usesPurchaseAttribute: usesPurchaseAttribute, everyone: everyone)
        case .unknown:
            resolve(campaignID: nil, subject: subject, usesPurchaseAttribute: false, everyone: everyone)
        }
    }

    /// The creator's own attribute for the account `subject`, the token's `sub` and the catalog's owner: nil unless
    /// `CatalogEnvelope.isEnvelopeAttribute` accepts it for that owner, which needs a bare lowercase account UUID.
    /// `subject` is used as it is, never lowercased or trimmed. It never gives another kind of value.
    public static func creatorAttribute(subject: String?) -> String? {
        guard let subject else { return nil }
        let attribute = CatalogEnvelope.creatorAttribute(subject: subject)
        guard isCreatorAttribute(attribute), !isPurchaseAttribute(attribute) else { return nil }
        return CatalogEnvelope.isEnvelopeAttribute(attribute, owner: subject) ? attribute : nil
    }

    /// The purchase attribute for the account `subject`, under the same rule as
    /// `creatorAttribute(subject:)`.
    public static func purchaseAttribute(subject: String?) -> String? {
        guard let subject else { return nil }
        let attribute = CatalogEnvelope.purchaseAttribute(subject: subject)
        guard isPurchaseAttribute(attribute), !isCreatorAttribute(attribute) else { return nil }
        return CatalogEnvelope.isEnvelopeAttribute(attribute, owner: subject) ? attribute : nil
    }

    /// Whether a catalog of the account `owner` may be sealed under `attribute`: one that
    /// `CatalogEnvelope.isEnvelopeAttribute` accepts for `owner` (a numeric campaign's, or `owner`'s own
    /// creator, purchase or official attribute, byte for byte), and never an official attribute while
    /// `everyoneAudience` is off. Another account's value and a value with an id that is not a bare lowercase UUID
    /// are refused. Every envelope that is sealed passes it (`CatalogTagService.permitsSeal`).
    public static func permitsEnvelopeAttribute(_ attribute: String, owner: String, everyoneAudience: Bool) -> Bool {
        guard CatalogEnvelope.isEnvelopeAttribute(attribute, owner: owner) else { return false }
        return everyoneAudience || !isOfficialAttribute(attribute)
    }

    /// Whether a recording of the signed-in account `account` may be protected for the audience attributes `fqns`. A
    /// value of an account's own kind (creator, purchase or official) stands alone and is `account`'s own, byte for
    /// byte as `creatorAttribute(subject:)`, `purchaseAttribute(subject:)` and, only while `everyoneAudience` is on,
    /// `officialAttribute(subject:)` build it. So another account's value, a value with an id in another spelling, two
    /// account values, and an account value beside a Patreon value are refused. Patreon values alone are left to the
    /// app that builds them. An empty list is refused.
    ///
    /// The one pair an account's value may be part of is a paid recording's in a catalog for everyone:
    /// `isPaidInEveryoneCatalog(_:account:)`, only with `everyoneAudience` and `paidInEveryoneCatalog` both on.
    public static func permitsRecordingAudience(_ fqns: [String], account: String, everyoneAudience: Bool,
                                                paidInEveryoneCatalog: Bool = false) -> Bool {
        guard !fqns.isEmpty else { return false }
        // By prefix alone, so a value with no id at all counts as an account's value too.
        let prefixes = [CatalogEnvelope.creatorAttributePrefix, CatalogEnvelope.purchaseAttributePrefix,
                        CatalogEnvelope.officialAttributePrefix]
        guard fqns.contains(where: { fqn in prefixes.contains { fqn.hasPrefix($0) } }) else { return true }
        if everyoneAudience, paidInEveryoneCatalog, isPaidInEveryoneCatalog(fqns, account: account) { return true }
        guard fqns.count == 1, let only = fqns.first else { return false }
        let own = [creatorAttribute(subject: account), purchaseAttribute(subject: account),
                   everyoneAudience ? officialAttribute(subject: account) : nil].compactMap { $0 }
        return own.contains { $0.utf8.elementsEqual(only.utf8) }
    }

    /// Whether `fqns` are a paid recording's in a catalog for everyone: `account`'s own official attribute,
    /// once, and beside it either `account`'s own purchase attribute and nothing more, or one Patreon campaign and one
    /// or more tiers of that campaign. So the creator's own attribute, a purchase value with a Patreon one, a tier
    /// without its campaign, a campaign without a tier, another account's value, a value twice and anything further
    /// are not. The account's values are compared byte for byte, as `permitsRecordingAudience` compares them.
    public static func isPaidInEveryoneCatalog(_ fqns: [String], account: String) -> Bool {
        guard let official = officialAttribute(subject: account) else { return false }
        let paid = fqns.filter { !$0.utf8.elementsEqual(official.utf8) }
        guard paid.count == fqns.count - 1 else { return false }
        if paid.count == 1, let purchase = purchaseAttribute(subject: account),
           paid[0].utf8.elementsEqual(purchase.utf8) {
            return true
        }
        return isOneCampaignWithTiers(paid)
    }

    /// Whether `fqns` are one campaign's attribute and one or more tiers of that campaign, each once and in the
    /// spelling tier values have: a numeric campaign id, and a tier value of that id, `_` and a slug.
    private static func isOneCampaignWithTiers(_ fqns: [String]) -> Bool {
        let campaignPrefix = CatalogEnvelope.campaignAttributePrefix
        let campaigns = fqns.filter { $0.hasPrefix(campaignPrefix) }
        guard campaigns.count == 1, let campaign = campaigns.first else { return false }
        let id = String(campaign.dropFirst(campaignPrefix.count))
        guard isCampaignID(id) else { return false }
        let tierPrefix = "\(campaignTierPrefix)\(id)_"
        let tiers = fqns.filter { !$0.hasPrefix(campaignPrefix) }
        guard !tiers.isEmpty, Set(tiers).count == tiers.count else { return false }
        return tiers.allSatisfy { tier in
            guard tier.hasPrefix(tierPrefix) else { return false }
            let slug = tier.dropFirst(tierPrefix.count).utf8
            return !slug.isEmpty && slug.allSatisfy { byte in
                (0x30...0x39).contains(byte) || (0x61...0x7A).contains(byte) || byte == 0x2D
            }
        }
    }

    /// The prefix of a campaign tier's attribute; `<campaign id>_<tier slug>` follows.
    static let campaignTierPrefix = "https://patreon.arkavo.com/attr/campaign-tier/value/"

    /// Whether `id` is a campaign id the platform grants (`^[0-9]+$`).
    public static func isCampaignID(_ id: String?) -> Bool {
        guard let id, !id.isEmpty else { return false }
        return id.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
    }

    /// The official attribute for the account `subject`, under the same rule as `creatorAttribute(subject:)`.
    public static func officialAttribute(subject: String?) -> String? {
        guard let subject else { return nil }
        let attribute = CatalogEnvelope.officialAttribute(subject: subject)
        guard isOfficialAttribute(attribute), !isCreatorAttribute(attribute), !isPurchaseAttribute(attribute) else {
            return nil
        }
        return CatalogEnvelope.isEnvelopeAttribute(attribute, owner: subject) ? attribute : nil
    }

    /// Whether `fqn` is some account's official attribute.
    public static func isOfficialAttribute(_ fqn: String) -> Bool {
        fqn.count > CatalogEnvelope.officialAttributePrefix.count && fqn.hasPrefix(CatalogEnvelope.officialAttributePrefix)
    }

    /// Whether `fqn` is some account's creator attribute.
    public static func isCreatorAttribute(_ fqn: String) -> Bool {
        fqn.count > CatalogEnvelope.creatorAttributePrefix.count && fqn.hasPrefix(CatalogEnvelope.creatorAttributePrefix)
    }

    /// Whether `fqn` is some account's purchase attribute.
    public static func isPurchaseAttribute(_ fqn: String) -> Bool {
        fqn.count > CatalogEnvelope.purchaseAttributePrefix.count && fqn.hasPrefix(CatalogEnvelope.purchaseAttributePrefix)
    }
}

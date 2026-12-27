import Foundation

/// What a protected recording's policy says of its content: members beside `uuid` and `body`, and attributes after the
/// audience's. `ContentMarkingScheme` and `contentCategories(of:)` make one.
public struct ContentMarking: Sendable {
    /// Top-level members of the policy. `uuid` and `body` are the builder's own and are never replaced.
    public let policyMembers: [String: any Sendable]
    /// Attribute values written after the audience's, in this order.
    public let attributeFQNs: [String]
    /// Whether the policy's JSON escapes its slashes. It reads the same either way; each marking keeps the bytes it is
    /// known by.
    let escapesSlashes: Bool

    init(policyMembers: [String: any Sendable] = [:], attributeFQNs: [String] = [], escapesSlashes: Bool = true) {
        self.policyMembers = policyMembers
        self.attributeFQNs = attributeFQNs
        self.escapesSlashes = escapesSlashes
    }

    /// The prefix of the values that name a content category.
    static let contentCategoryPrefix = "https://arkavo.net/attr/content-category/value/"

    /// What a recording's tags are written as, in every app: a content category as an attribute for each tag, nudity then
    /// violence, or `none` alone for no tag. So there is always one, none twice, and never `none` beside another.
    public static func contentCategories(of tags: Set<SensitiveContentType>) -> ContentMarking {
        let categories = SensitiveContentType.allCases.filter(tags.contains).map(\.rawValue)
        return ContentMarking(attributeFQNs: (categories.isEmpty ? ["none"] : categories).map { contentCategoryPrefix + $0 },
                              escapesSlashes: false)
    }
}

/// How a classification is written into a policy. One value, for the policy builder and the catalog alike, so both go by
/// the same one. The two there are, `classification` and `contentCategory`, are the ones a viewer reads: an app chooses one
/// and makes none.
public struct ContentMarkingScheme: Sendable {
    /// Prefixes of the attribute values that say what a recording shows, never who it is for. A recording's audience is
    /// never read from a value with one of them.
    public let attributePrefixes: [String]
    public let marking: @Sendable (SafetyClassification) -> ContentMarking

    init(attributePrefixes: [String], marking: @escaping @Sendable (SafetyClassification) -> ContentMarking) {
        self.attributePrefixes = attributePrefixes
        self.marking = marking
    }

    /// Whether `fqn` says what a recording shows.
    func isMarking(_ fqn: String) -> Bool {
        attributePrefixes.contains { fqn.hasPrefix($0) }
    }

    /// `fqns` without the values that say what a recording shows, in the same order: whom a policy with these attributes
    /// is for. Take a new archive's audience from this when it repeats an earlier archive's.
    public func audience(of fqns: [String]) -> [String] {
        fqns.filter { !isMarking($0) }
    }

    /// `arkavo:classification`, and no attribute. A content category in a recording's policy is no audience.
    public static let classification = ContentMarkingScheme(attributePrefixes: [ContentMarking.contentCategoryPrefix]) {
        ContentMarking(policyMembers: [SafetyClassification.policyKey: $0.policyValue])
    }

    /// The content categories of everything flagged (`ContentMarking.contentCategories(of:)`), and no
    /// `arkavo:classification`.
    public static let contentCategory = ContentMarkingScheme(attributePrefixes: [ContentMarking.contentCategoryPrefix]) {
        .contentCategories(of: $0.flagged)
    }

    /// The scheme an app uses that chooses none.
    public static let shipped = classification
}

/// Why there is no policy to protect a recording under.
public enum FairPlayProtectionError: Error, Equatable {
    /// Nothing names who the recording is for.
    case noTier
    /// The policy to protect under has no Policy ID (`CatalogContentID.assetID(forPolicyJSON:)`).
    case invalidPolicyID
}

/// Builds the TDF policy object for a FairPlay recording.
///
/// It is the input of ArkavoMediaKit's FairPlay packaging and of nothing else. The packaging adds the `arkavo:` members of a
/// protected recording to it, such as `arkavo:components`, and **only the packaging makes a recording that can be
/// published**: `IrohPublisher` and `CatalogTagService` refuse a policy with no such member (`.recordingNotPackaged`).
///
/// ArkavoMediaKit embeds it as `encryptionInformation.policy` and binds it with the archive's key. The policy `uuid` is
/// the FairPlay content-key id (`skd://<uuid>`). What a recording shows sits inside the policy, so the binding covers it.
public enum TDFPolicyBuilder {
    /// TDF policy JSON: `{"body": {"dataAttributes", "dissem"}, "uuid"}`, and with the shipped marking
    /// `"arkavo:classification": {"filter", "flagged", "v"}` before them. The marking's own attributes follow the audience's.
    ///
    /// `attributeFQNs` is the recording's audience. A value in it that says what a recording shows, an earlier archive's,
    /// is dropped (`ContentMarkingScheme.audience(of:)`): the marking is the only source of those. Throws
    /// `FairPlayProtectionError.noTier` when no audience is left: a FairPlay policy always has data attributes, so
    /// ArkavoMediaKit's placeholder policy is never written.
    /// - Parameter uuid: A fresh one for every archive. Pass one only to compare bytes.
    public static func policyJSON(
        attributeFQNs: [String],
        classification: SafetyClassification,
        scheme: ContentMarkingScheme = .shipped,
        uuid: UUID = UUID()
    ) throws -> Data {
        try policyJSON(audience: scheme.audience(of: attributeFQNs), marking: scheme.marking(classification), uuid: uuid)
    }

    /// TDF policy JSON for a recording its creator tagged after the analysis: `{"body": {"dataAttributes", "dissem"}, "uuid"}`,
    /// where the content categories of the tags follow the audience's attributes. It takes no scheme, so it never has
    /// `arkavo:classification`. The rest is as for a classification.
    public static func policyJSON(attributeFQNs: [String], tagging: SafetyTagging, uuid: UUID = UUID()) throws -> Data {
        try policyJSON(audience: ContentMarkingScheme.contentCategory.audience(of: attributeFQNs),
                       marking: .contentCategories(of: tagging.tags), uuid: uuid)
    }

    private static func policyJSON(audience: [String], marking: ContentMarking, uuid: UUID) throws -> Data {
        guard !audience.isEmpty else { throw FairPlayProtectionError.noTier }
        var policy: [String: Any] = marking.policyMembers
        policy["uuid"] = uuid.uuidString.lowercased()
        policy["body"] = [
            "dataAttributes": (audience + marking.attributeFQNs).map { ["attribute": $0] },
            "dissem": [String](),
        ]
        // The binding is taken over the base64 of THIS exact byte string: keep `.sortedKeys` (deterministic key order).
        return try JSONSerialization.data(
            withJSONObject: policy, options: marking.escapesSlashes ? [.sortedKeys] : [.sortedKeys, .withoutEscapingSlashes])
    }
}

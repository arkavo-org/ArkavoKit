import ArkavoMediaKit
@testable import ArkavoPublishing
import XCTest

/// The policy a recording is protected under passes the check ArkavoMediaKit's packager runs before it takes the policy
/// uuid as the content-key id, and carries the classification exactly as a viewer reads it.
final class TDFPolicyBuilderTests: XCTestCase {
    private let fqns = [
        "https://patreon.arkavo.com/attr/campaign/value/12345",
        "https://patreon.arkavo.com/attr/campaign-tier/value/12345_gold-tier",
    ]
    private let fixtureUUID = UUID(uuidString: "3f1c9e2a-7b4d-4e8f-9a21-5c6d7e8f9a0b")!

    /// A classification from the real filter, run with a stub analyzer.
    private func classification(
        declared: ContentDeclaration = ContentDeclaration(nudity: false, violence: false),
        detected: Set<SensitiveContentFindings.Detected> = []
    ) async throws -> SafetyClassification {
        let analyzer = StubSensitiveContentAnalyzer(
            findings: .success(SensitiveContentFindings(isSensitive: !detected.isEmpty, detected: detected)))
        return try await SafetyFilter.classify(
            videoAt: GoldenMovies.plain, declaration: declared, analyzer: analyzer)
    }

    private func object(_ json: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
    }

    private func classificationObject(_ json: Data) throws -> [String: Any] {
        try XCTUnwrap(object(json)[SafetyClassification.policyKey] as? [String: Any])
    }

    func testPolicyPassesTheFairPlayPolicyCheck() async throws {
        let json = try TDFPolicyBuilder.policyJSON(attributeFQNs: fqns, classification: await classification())
        let uuid = try FairPlayPolicy.uuid(ofPolicyJSON: json)
        XCTAssertEqual(uuid, uuid.lowercased(), "the packager refuses an upper-case uuid")
        XCTAssertNotNil(UUID(uuidString: uuid))

        let object = try object(json)
        XCTAssertEqual(object["uuid"] as? String, uuid)
        let body = try XCTUnwrap(object["body"] as? [String: Any])
        let attributes = try XCTUnwrap(body["dataAttributes"] as? [[String: String]])
        XCTAssertEqual(attributes.map { $0["attribute"] }, fqns)
        XCTAssertEqual(body["dissem"] as? [String], [])
        XCTAssertEqual(Set(object.keys), ["arkavo:classification", "body", "uuid"],
                       "the classification is a top-level sibling of uuid and body")
    }

    func testEachPolicyGetsAFreshUUID() async throws {
        let clean = try await classification()
        let first = try FairPlayPolicy.uuid(ofPolicyJSON: TDFPolicyBuilder.policyJSON(attributeFQNs: fqns, classification: clean))
        let second = try FairPlayPolicy.uuid(ofPolicyJSON: TDFPolicyBuilder.policyJSON(attributeFQNs: fqns, classification: clean))
        XCTAssertNotEqual(first, second, "the uuid is the content-key id, one per archive")
    }

    func testCleanRecordingIsPassedWithNothingFlagged() async throws {
        let json = try TDFPolicyBuilder.policyJSON(attributeFQNs: fqns, classification: await classification())
        let value = try classificationObject(json)
        XCTAssertEqual(value["filter"] as? String, "passed")
        XCTAssertEqual(value["flagged"] as? [String], [])
        XCTAssertTrue(String(decoding: json, as: UTF8.self)
            .contains(#""arkavo:classification":{"filter":"passed","flagged":[],"v":1}"#))
    }

    func testFlaggedTypesAreWrittenNudityThenViolence() async throws {
        let cases: [(ContentDeclaration, Set<SensitiveContentFindings.Detected>, [String])] = [
            (ContentDeclaration(nudity: true, violence: false), [], ["nudity"]),
            (ContentDeclaration(nudity: false, violence: true), [], ["violence"]),
            (ContentDeclaration(nudity: false, violence: false), [.sexuallyExplicit], ["nudity"]),
            (ContentDeclaration(nudity: false, violence: false), [.goreOrViolence], ["violence"]),
            (ContentDeclaration(nudity: false, violence: true), [.sexuallyExplicit], ["nudity", "violence"]),
            (ContentDeclaration(nudity: true, violence: true), [.goreOrViolence, .sexuallyExplicit], ["nudity", "violence"]),
        ]
        for (declared, detected, expected) in cases {
            let c = try await classification(declared: declared, detected: detected)
            // Several builds: the order must not depend on Set iteration order.
            for _ in 0 ..< 5 {
                let json = try TDFPolicyBuilder.policyJSON(attributeFQNs: fqns, classification: c)
                XCTAssertEqual(try classificationObject(json)["flagged"] as? [String], expected,
                               "declared \(declared), detected \(detected)")
            }
        }
    }

    func testVersionIsTheJSONInteger1AndTheObjectHasThreeKeys() async throws {
        let json = try TDFPolicyBuilder.policyJSON(
            attributeFQNs: fqns, classification: await classification(declared: ContentDeclaration(nudity: true, violence: true)))
        let value = try classificationObject(json)
        XCTAssertEqual(Set(value.keys), ["v", "filter", "flagged"], "no audio key, nothing else")
        let version = try XCTUnwrap(value["v"] as? NSNumber)
        XCTAssertFalse(CFNumberIsFloatType(version), "v is an integer, not 1.0")
        XCTAssertNotEqual(CFGetTypeID(version), CFBooleanGetTypeID())
        XCTAssertEqual(version.intValue, 1)
        XCTAssertTrue(String(decoding: json, as: UTF8.self).contains(#","v":1}"#), "written as the number text 1")
    }

    func testACreatorOnlyPolicyCarriesTheCreatorsAttributeAloneWithTheClassification() async throws {
        let creator = try XCTUnwrap(CatalogAudience.creatorAttribute(subject: TestTokens.sub))
        let flagged = try await classification(declared: ContentDeclaration(nudity: true, violence: false))
        let json = try TDFPolicyBuilder.policyJSON(attributeFQNs: [creator], classification: flagged)
        XCTAssertNoThrow(try FairPlayPolicy.uuid(ofPolicyJSON: json), "the packager accepts it")

        let object = try object(json)
        let body = try XCTUnwrap(object["body"] as? [String: Any])
        let attributes = try XCTUnwrap(body["dataAttributes"] as? [[String: String]])
        XCTAssertEqual(attributes, [["attribute": "https://arkavo.net/attr/creator/value/\(TestTokens.sub)"]],
                       "one attribute: no campaign or tier beside it, which the platform would AND")
        XCTAssertEqual(body["dissem"] as? [String], [])
        XCTAssertEqual(try classificationObject(json)["flagged"] as? [String], ["nudity"], "classified as any recording is")
    }

    func testEmptyAttributesNeverProduceAPolicy() async throws {
        let clean = try await classification()
        XCTAssertThrowsError(try TDFPolicyBuilder.policyJSON(attributeFQNs: [], classification: clean)) { error in
            XCTAssertEqual(error as? FairPlayProtectionError, .noTier)
        }
    }

    func testBuilderWritesTheFixturesByteForByte() async throws {
        let cases: [(Data, ContentDeclaration)] = [
            (SafetyClassificationFixtures.clean, ContentDeclaration(nudity: false, violence: false)),
            (SafetyClassificationFixtures.nudity, ContentDeclaration(nudity: true, violence: false)),
            (SafetyClassificationFixtures.violence, ContentDeclaration(nudity: false, violence: true)),
            (SafetyClassificationFixtures.nudityAndViolence, ContentDeclaration(nudity: true, violence: true)),
        ]
        for (fixture, declared) in cases {
            let json = try TDFPolicyBuilder.policyJSON(
                attributeFQNs: fqns, classification: await classification(declared: declared), uuid: fixtureUUID)
            XCTAssertEqual(String(decoding: json, as: UTF8.self),
                           String(decoding: fixture, as: UTF8.self))
        }
    }

    func testFixturesReadAsTheViewerReadsThem() throws {
        let readable: [(Data, [String])] = [
            (SafetyClassificationFixtures.clean, []),
            (SafetyClassificationFixtures.nudity, ["nudity"]),
            (SafetyClassificationFixtures.violence, ["violence"]),
            (SafetyClassificationFixtures.nudityAndViolence, ["nudity", "violence"]),
        ]
        for (json, flagged) in readable {
            XCTAssertEqual(ViewerClassificationRule.flagged(policyJSON: json), flagged)
            XCTAssertEqual(try FairPlayPolicy.uuid(ofPolicyJSON: json), "3f1c9e2a-7b4d-4e8f-9a21-5c6d7e8f9a0b")
        }
        for json in [SafetyClassificationFixtures.noClassification, SafetyClassificationFixtures.unknownVersion] {
            XCTAssertNil(ViewerClassificationRule.flagged(policyJSON: json), "must be unreadable")
            XCTAssertNoThrow(try FairPlayPolicy.uuid(ofPolicyJSON: json), "otherwise a valid policy")
        }
    }

    // MARK: - An earlier archive's attributes

    /// The shipped marking writes no attribute, and still a content category an earlier archive carries is no audience.
    func testTheShippedMarkingKeepsAContentCategoryOutOfTheAudience() async throws {
        let category = "https://arkavo.net/attr/content-category/value/nudity"
        let scheme = ContentMarkingScheme.shipped
        XCTAssertEqual(scheme.audience(of: [category] + fqns + [category]), fqns)
        XCTAssertEqual(scheme.audience(of: ["https://example.com/attr/content-category/value/nudity"]).count, 1)

        let checked = try await classification(declared: ContentDeclaration(nudity: false, violence: false))
        let json = try TDFPolicyBuilder.policyJSON(attributeFQNs: fqns + [category], classification: checked,
                                                   uuid: fixtureUUID)
        XCTAssertEqual(String(decoding: json, as: UTF8.self),
                       String(decoding: SafetyClassificationFixtures.clean, as: UTF8.self))
        XCTAssertThrowsError(try TDFPolicyBuilder.policyJSON(attributeFQNs: [category], classification: checked)) {
            XCTAssertEqual($0 as? FairPlayProtectionError, .noTier)
        }
    }

    // MARK: - Another marking scheme

    /// What tags are written as is one function's, for either result. `GoldenTests` holds the policies to their recorded bytes.
    func testTagsAreWrittenAsOneCategoryEachOrNone() throws {
        let prefix = "https://arkavo.net/attr/content-category/value/"
        for (tags, categories) in [([], ["none"]), ([.nudity], ["nudity"]), ([.violence], ["violence"]),
                                   ([.violence, .nudity], ["nudity", "violence"])] as [(Set<SensitiveContentType>, [String])] {
            for _ in 0 ..< 5 {
                let marking = ContentMarking.contentCategories(of: tags)
                XCTAssertEqual(marking.attributeFQNs, categories.map { prefix + $0 })
                XCTAssertTrue(marking.policyMembers.isEmpty)
                XCTAssertEqual(Set(marking.attributeFQNs).count, marking.attributeFQNs.count, "none twice")
                XCTAssertEqual(marking.attributeFQNs.contains(prefix + "none"), marking.attributeFQNs == [prefix + "none"],
                               "none is alone")
            }
        }
    }

    /// An app that classifies in one step can write categories as well: of all that is flagged.
    func testTheCategorySchemeWritesWhatIsFlagged() async throws {
        let scheme = ContentMarkingScheme.contentCategory
        let marked = try await classification(declared: ContentDeclaration(nudity: false, violence: true), detected: [.sexuallyExplicit])
        let json = try TDFPolicyBuilder.policyJSON(attributeFQNs: fqns, classification: marked, scheme: scheme)
        XCTAssertNoThrow(try FairPlayPolicy.uuid(ofPolicyJSON: json), "the packager accepts it")
        let object = try object(json)
        XCTAssertEqual(Set(object.keys), ["body", "uuid"], "no classification beside the categories")
        let body = try XCTUnwrap(object["body"] as? [String: Any])
        let attributes = try XCTUnwrap(body["dataAttributes"] as? [[String: String]]).compactMap { $0["attribute"] }
        XCTAssertEqual(attributes, fqns + ContentMarking.contentCategories(of: [.nudity, .violence]).attributeFQNs)
        for scheme in [scheme, .shipped] {
            XCTAssertEqual(scheme.audience(of: attributes), fqns, "a new archive's audience has none of them")
        }
    }

    /// A scheme that marks with attributes: they follow the audience's, a mark the audience carries in is dropped, and
    /// the builder's own members stay.
    func testASchemeSaysWhatTheMarkingIs() async throws {
        let prefix = "https://example.com/attr/shows/value/"
        let scheme = ContentMarkingScheme(attributePrefixes: [prefix]) { found in
            ContentMarking(policyMembers: ["example:marking": found.flaggedInOrder.map(\.rawValue), "uuid": "not this"],
                           attributeFQNs: found.flaggedInOrder.map { prefix + $0.rawValue })
        }
        let flagged = try await classification(declared: ContentDeclaration(nudity: true, violence: true))
        let json = try TDFPolicyBuilder.policyJSON(attributeFQNs: fqns + [prefix + "earlier"], classification: flagged,
                                                   scheme: scheme, uuid: fixtureUUID)
        let object = try object(json)
        XCTAssertEqual(Set(object.keys), ["body", "example:marking", "uuid"])
        XCTAssertEqual(object["example:marking"] as? [String], ["nudity", "violence"])
        XCTAssertEqual(object["uuid"] as? String, fixtureUUID.uuidString.lowercased())
        let body = try XCTUnwrap(object["body"] as? [String: Any])
        let attributes = try XCTUnwrap(body["dataAttributes"] as? [[String: String]])
        XCTAssertEqual(attributes.map { $0["attribute"] }, fqns + [prefix + "nudity", prefix + "violence"])

        XCTAssertThrowsError(try TDFPolicyBuilder.policyJSON(attributeFQNs: [prefix + "earlier"], classification: flagged,
                                                             scheme: scheme)) {
            XCTAssertEqual($0 as? FairPlayProtectionError, .noTier, "a mark names no audience")
        }
    }
}

/// Policies as written for the attributes and the uuid the tests use, byte for byte.
enum SafetyClassificationFixtures {
    static let clean = policy(classification: #"{"filter":"passed","flagged":[],"v":1}"#)
    static let nudity = policy(classification: #"{"filter":"passed","flagged":["nudity"],"v":1}"#)
    static let violence = policy(classification: #"{"filter":"passed","flagged":["violence"],"v":1}"#)
    static let nudityAndViolence = policy(classification: #"{"filter":"passed","flagged":["nudity","violence"],"v":1}"#)
    static let unknownVersion = policy(classification: #"{"filter":"passed","flagged":[],"v":2}"#)
    static let noClassification = policy(classification: nil)

    private static func policy(classification: String?) -> Data {
        let member = classification.map { #""arkavo:classification":\#($0),"# } ?? ""
        return Data((#"{\#(member)"body":{"dataAttributes":["#
                + #"{"attribute":"https:\/\/patreon.arkavo.com\/attr\/campaign\/value\/12345"},"#
                + #"{"attribute":"https:\/\/patreon.arkavo.com\/attr\/campaign-tier\/value\/12345_gold-tier"}],"#
                + #""dissem":[]},"uuid":"3f1c9e2a-7b4d-4e8f-9a21-5c6d7e8f9a0b"}"#).utf8)
    }
}

/// How a viewer reads the bound classification: the flagged types, or nil when the classification is missing or unreadable.
enum ViewerClassificationRule {
    static func flagged(policyJSON: Data) -> [String]? {
        guard let policy = try? JSONSerialization.jsonObject(with: policyJSON) as? [String: Any],
              let value = policy["arkavo:classification"] as? [String: Any],
              Set(value.keys) == ["v", "filter", "flagged"],
              let version = value["v"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), !CFNumberIsFloatType(version), version.intValue == 1,
              value["filter"] as? String == "passed",
              let flagged = value["flagged"] as? [String],
              Set(flagged).count == flagged.count,
              flagged.allSatisfy({ ["nudity", "violence"].contains($0) })
        else { return nil }
        return flagged
    }
}

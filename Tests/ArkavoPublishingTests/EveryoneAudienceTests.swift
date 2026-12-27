import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// Everyone on Arkavo: the creator's choice, per catalog, to seal the catalog and every recording protected from then on
/// for `https://arkavo.net/attr/official/value/<account id>`, whatever campaign the token names. While it is off it is
/// offered to no account, a stored choice counts for nothing, and nothing is sealed under an official attribute. What the
/// platform is asked, and what its other answers do, is `EveryoneAudienceDecisionTests`. The catalog cycle runs against
/// the stub node, a passkey that signs real assertions and a sealer that writes real ZTDFs, so `CatalogPublicationCheck`
/// judges every envelope. No network.
@MainActor
final class EveryoneAudienceTests: XCTestCase {
    private let sub = CatalogFixtures.sub
    private var officialFQN: String { "https://arkavo.net/attr/official/value/\(sub)" }
    private var creatorFQN: String { "https://arkavo.net/attr/creator/value/\(sub)" }
    private let campaignFQN = CatalogFixtures.campaignFQN
    /// A fourth payload hash, beside `CatalogFixtures.hashA`, `hashB` and `hashC`.
    private let hashD = String(repeating: "12", count: 32)
    /// 2026-10-19T01:02:03Z.
    private nonisolated static let now = Date(timeIntervalSince1970: 1_792_371_723)
    private static let validToken = TestTokens.token(sub: TestTokens.sub, exp: 1_792_371_723 + 3600)
    /// An account a permission allows in these tests.
    private let allowed = "0d0e0f0a-0000-4000-8000-000000000003"

    /// A permission that permits `account` alone, byte for byte, as a platform's policy would.
    private func allowingOnly(_ account: String) -> EveryoneAudiencePermission {
        EveryoneAudiencePermission { $0.utf8.elementsEqual(account.utf8) ? .permitted : .denied }
    }

    /// The choice while it is on, for `allowed` alone.
    private func enabledChoice(_ defaults: UserDefaults) -> CatalogAudienceChoice {
        CatalogAudienceChoice(storage: .userDefaults(defaults), key: TestKeys.everyone, permission: allowingOnly(allowed), isEnabled: true)
    }

    /// A recording manifest protected for everyone on Arkavo: the account's official attribute and nothing else.
    private var officialManifest: Data { CatalogFixtures.recordingManifest(attributes: [officialFQN]) }

    private func suite() -> UserDefaults { ThrowawayDefaults.make(for: self) }

    // MARK: - Who is offered the choice

    func testWhileItIsOffNothingIsAskedAndNothingIsOffered() async throws {
        // Even a permission that permits every account is never asked.
        let asks = Asks()
        let permissive = EveryoneAudiencePermission { asked in
            asks.note(asked)
            return .permitted
        }
        let defaults = suite()
        let off = CatalogAudienceChoice(storage: .userDefaults(defaults), key: TestKeys.everyone, permission: permissive)
        XCTAssertFalse(off.isEnabled, "off is the default")
        for stored in [false, true] {
            for account in [sub, allowed, TestTokens.owner] { off.setChosen(stored, sub: account) }
            for account in [sub, allowed, TestTokens.owner, nil] as [String?] {
                let offered = await off.isOffered(sub: account)
                XCTAssertFalse(offered, "\(account ?? "signed out"), stored: \(stored)")
                let everyone = try await off.isEveryone(sub: account)
                XCTAssertFalse(everyone, "\(account ?? "signed out"), stored: \(stored)")
            }
        }
        XCTAssertEqual(asks.all, [], "the permission is never asked while the choice is off")
    }

    func testOnlyAnAccountThePermissionAllowsIsOfferedTheChoice() async throws {
        let permission = allowingOnly(allowed)
        let allowedMay = await permission.answer(sub: allowed, keepsDenial: true)
        XCTAssertEqual(allowedMay, .permitted)
        XCTAssertNotEqual(allowed, sub, "the tests' own account is another account")
        XCTAssertNotNil(CatalogAudience.officialAttribute(subject: allowed), "a lowercase canonical UUID")
        // Another account, the same id in another spelling, and a username or a handle.
        for other in [sub, TestTokens.owner, allowed.uppercased(), "arkavo:\(allowed)", " \(allowed)", "arkavo", "Arkavo", ""] {
            let may = await permission.answer(sub: other, keepsDenial: true)
            XCTAssertEqual(may, .denied, other)
        }

        let choice = enabledChoice(suite())
        let offeredToAllowed = await choice.isOffered(sub: allowed)
        XCTAssertTrue(offeredToAllowed)
        for other in [sub, TestTokens.owner, allowed.uppercased(), "arkavo"] {
            let offered = await choice.isOffered(sub: other)
            XCTAssertFalse(offered, other)
        }
        let offeredSignedOut = await choice.isOffered(sub: nil)
        XCTAssertFalse(offeredSignedOut, "signed out, it is not offered")
        let everyoneSignedOut = try await choice.isEveryone(sub: nil)
        XCTAssertFalse(everyoneSignedOut)
    }

    func testTheChoiceIsKeptPerAccountAndIsOffUntilChosen() async throws {
        let defaults = suite()
        let choice = enabledChoice(defaults)
        XCTAssertFalse(choice.isChosen(sub: allowed), "off by default")
        let offByDefault = try await choice.isEveryone(sub: allowed)
        XCTAssertFalse(offByDefault)

        choice.setChosen(true, sub: allowed)
        XCTAssertTrue(choice.isChosen(sub: allowed))
        let on = try await choice.isEveryone(sub: allowed)
        XCTAssertTrue(on)
        XCTAssertFalse(choice.isChosen(sub: sub), "another account on this device keeps its own choice")
        XCTAssertEqual(defaults.dictionary(forKey: TestKeys.everyone) as? [String: Bool], [allowed: true])
        // Another store over the same defaults reads it: the choice is what is stored.
        XCTAssertTrue(enabledChoice(defaults).isChosen(sub: allowed))

        // Switching back is allowed, and leaves nothing behind.
        choice.setChosen(false, sub: allowed)
        XCTAssertFalse(choice.isChosen(sub: allowed))
        let off = try await choice.isEveryone(sub: allowed)
        XCTAssertFalse(off)
        XCTAssertEqual(defaults.dictionary(forKey: TestKeys.everyone)?.count, 0)

        // Only `true` is a choice.
        defaults.set([allowed: "yes", sub: 0, TestTokens.owner: false] as [String: Any], forKey: TestKeys.everyone)
        for account in [allowed, sub, TestTokens.owner] { XCTAssertFalse(choice.isChosen(sub: account), account) }
    }

    func testOnlyAStoredBooleanTrueIsAChoice() async throws {
        let defaults = suite()
        let choice = enabledChoice(defaults)
        // A number or a string that would read as true is not the creator's choice.
        let notChoices: [Any] = [1, NSNumber(value: 1), 1.0, "true", "YES", "1", false, 0, [true], ["on": true]]
        for value in notChoices {
            defaults.set([allowed: value], forKey: TestKeys.everyone)
            XCTAssertFalse(choice.isChosen(sub: allowed), "\(value)")
            let everyone = try await choice.isEveryone(sub: allowed)
            XCTAssertFalse(everyone, "\(value)")
        }
        // Nor is a value under the key that is no dictionary of accounts.
        for value in [true, "yes", [allowed]] as [Any] {
            defaults.set(value, forKey: TestKeys.everyone)
            XCTAssertFalse(choice.isChosen(sub: allowed), "\(value)")
        }
        defaults.set([allowed: true, sub: 1] as [String: Any], forKey: TestKeys.everyone)
        XCTAssertTrue(choice.isChosen(sub: allowed), "a stored Boolean true is")
        XCTAssertFalse(choice.isChosen(sub: sub))
    }

    func testForgettingAnAccountRemovesItsChoiceAndKeepsTheOthers() throws {
        let defaults = suite()
        let choice = enabledChoice(defaults)
        choice.setChosen(true, sub: allowed)
        choice.setChosen(true, sub: sub)

        CatalogAudienceChoice.forget(sub: allowed, in: .userDefaults(defaults), key: TestKeys.everyone)

        XCTAssertFalse(choice.isChosen(sub: allowed))
        XCTAssertTrue(choice.isChosen(sub: sub), "another account on this device keeps its own choice")
        XCTAssertEqual(defaults.dictionary(forKey: TestKeys.everyone) as? [String: Bool], [sub: true])

        CatalogAudienceChoice.forget(sub: sub, in: .userDefaults(defaults), key: TestKeys.everyone)
        XCTAssertNil(defaults.object(forKey: TestKeys.everyone), "nothing is left under the key")
        CatalogAudienceChoice.forget(sub: sub, in: .userDefaults(defaults), key: TestKeys.everyone)
        XCTAssertNil(defaults.object(forKey: TestKeys.everyone), "forgetting an account with no choice writes nothing")
    }

    func testWhileItIsOffAStoredChoiceIsNeitherReadNorForgotten() async throws {
        let choice = CatalogAudienceChoice(storage: .userDefaults(suite()), key: TestKeys.everyone,
                                           permission: EveryoneAudiencePermission { _ in .permitted })
        choice.setChosen(true, sub: sub)
        XCTAssertTrue(choice.isChosen(sub: sub), "the stored value is still there")
        let offered = await choice.isOffered(sub: sub)
        XCTAssertFalse(offered)
        let everyone = try await choice.isEveryone(sub: sub)
        XCTAssertFalse(everyone, "and the stored choice counts for nothing")

        // The audience is what it is without the choice.
        for campaign in [nil, CatalogFixtures.campaignID] as [String?] {
            XCTAssertEqual(CatalogAudience.resolve(campaignID: campaign, subject: sub, everyone: everyone),
                           CatalogAudience.resolve(campaignID: campaign, subject: sub), campaign ?? "no campaign")
        }

        // The catalog service, wired over the choice, seals for the campaign. Its own stores are another suite, so the
        // stored choice stays as it is.
        let h = try harness(choice: choice)
        let audience = try await h.service.audience()
        XCTAssertEqual(audience, .campaign(id: CatalogFixtures.campaignID))
        try await h.service.upsert(publication("rec-a", manifest: CatalogFixtures.recordingManifest))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [campaignFQN])
        XCTAssertTrue(choice.isChosen(sub: sub), "ignored, not forgotten")

        // On, an account the permission permits, with the same store, is for everyone.
        let allowing = CatalogAudienceChoice(storage: choice.storage, key: TestKeys.everyone,
                                             permission: EveryoneAudiencePermission { _ in .permitted }, isEnabled: true)
        let allowedEveryone = try await allowing.isEveryone(sub: sub)
        XCTAssertTrue(allowedEveryone, "on, only the permission decides")
        let malformed = await allowing.isOffered(sub: sub.uppercased())
        XCTAssertFalse(malformed, "an account that can have no official attribute is never offered it")
    }

    private final class Asks: @unchecked Sendable {
        private let lock = NSLock()
        private var subs: [String] = []

        var all: [String] { lock.withLock { subs } }
        func note(_ sub: String) { lock.withLock { subs.append(sub) } }
    }

    func testThePermissionIsAskedOncePerAccountInASession() async {
        let asks = Asks()
        let sub = sub
        let permission = EveryoneAudiencePermission { asked in
            asks.note(asked)
            return asked == sub ? .permitted : .denied
        }
        async let first = permission.answer(sub: sub, keepsDenial: true)
        async let second = permission.answer(sub: sub, keepsDenial: true)
        let answers = await [first, second]
        XCTAssertEqual(answers, [.permitted, .permitted])
        let again = await permission.answer(sub: sub, keepsDenial: true)
        XCTAssertEqual(again, .permitted)
        let other = await permission.answer(sub: TestTokens.owner, keepsDenial: true)
        XCTAssertEqual(other, .denied)
        let otherAgain = await permission.answer(sub: TestTokens.owner, keepsDenial: true)
        XCTAssertEqual(otherAgain, .denied)
        XCTAssertEqual(asks.all, [sub, TestTokens.owner], "one ask per account, whichever caller came first")
    }

    // MARK: - The rule

    func testTheOfficialAttributeIsBuiltFromTheAccountsOwnID() {
        XCTAssertEqual(CatalogAudience.officialAttribute(subject: sub), officialFQN)
        XCTAssertEqual(CatalogEnvelope.officialAttributePrefix, "https://arkavo.net/attr/official/value/")
        XCTAssertEqual(CatalogAudience.officialAttribute(subject: allowed), CatalogEnvelope.officialAttributePrefix + allowed)
        XCTAssertTrue(CatalogField.isAttributeFQN(officialFQN), "a value a recording's metadata can carry")
        XCTAssertEqual(CatalogAudience.everyone(attribute: officialFQN).attribute, officialFQN)
        XCTAssertNotEqual(CatalogAudience.everyone(attribute: officialFQN), .creator(attribute: officialFQN), "its own kind")

        // The same `sub` rule as the creator's own attribute: a bare lowercase account UUID, used as it is.
        let subjects: [String?] = [
            nil, "", "arkavo:\(sub)", sub.uppercased(), " \(sub)", "\(sub) ", "creator-1", String(sub.dropLast()),
            "../../creator/value/\(sub)", "https://arkavo.net/attr/official/value/\(sub)",
        ]
        for subject in subjects {
            XCTAssertNil(CatalogAudience.officialAttribute(subject: subject), subject ?? "nil")
        }

        // Each kind of attribute is read as its own kind only.
        XCTAssertTrue(CatalogAudience.isOfficialAttribute(officialFQN))
        XCTAssertFalse(CatalogAudience.isCreatorAttribute(officialFQN))
        XCTAssertFalse(CatalogAudience.isPurchaseAttribute(officialFQN))
        for other in [creatorFQN, CatalogFixtures.purchaseFQN, campaignFQN, CatalogFixtures.tierFQN,
                      CatalogEnvelope.officialAttributePrefix, "https://arkavo.net/attr/official/value", ""] {
            XCTAssertFalse(CatalogAudience.isOfficialAttribute(other), other)
        }
    }

    func testTheChoiceOutranksTheCampaign() {
        let everyone = CatalogAudience.everyone(attribute: officialFQN)
        // Whatever the token names: a campaign, none, or a campaign id that is no number.
        for campaign in [CatalogFixtures.campaignID, nil, "campaign-1", ""] as [String?] {
            for purchase in [false, true] {
                XCTAssertEqual(
                    CatalogAudience.resolve(campaignID: campaign, subject: sub, usesPurchaseAttribute: purchase, everyone: true),
                    everyone, "\(campaign ?? "nil"), \(purchase)")
            }
        }
        // An account that can have no official attribute has no audience: never the campaign's, never its own.
        for subject in [nil, "arkavo:\(sub)", sub.uppercased(), "creator-1"] as [String?] {
            for campaign in [CatalogFixtures.campaignID, nil] as [String?] {
                XCTAssertNil(CatalogAudience.resolve(campaignID: campaign, subject: subject, everyone: true),
                             "\(subject ?? "nil"), \(campaign ?? "nil")")
            }
        }
        // Without the choice the campaign decides, and with no campaign the account.
        XCTAssertEqual(CatalogAudience.resolve(campaignID: CatalogFixtures.campaignID, subject: sub, everyone: false),
                       .campaign(id: CatalogFixtures.campaignID))
        XCTAssertEqual(CatalogAudience.resolve(campaignID: nil, subject: sub, everyone: false), .creator(attribute: creatorFQN))
        XCTAssertNil(CatalogAudience.resolve(campaignID: "campaign-1", subject: sub, everyone: false))
        XCTAssertEqual(CatalogAudience.resolve(campaignID: nil, subject: sub),
                       CatalogAudience.resolve(campaignID: nil, subject: sub, everyone: false), "off is the default")
    }

    // MARK: - The policy

    func testAPolicyForEveryoneCarriesThatOneAudienceAttribute() async throws {
        let fqns = [officialFQN]
        let analyzer = StubSensitiveContentAnalyzer(findings: .success(SensitiveContentFindings(isSensitive: false, detected: [])))
        let classification = try await SafetyFilter.classify(
            videoAt: GoldenMovies.plain, declaration: ContentDeclaration(nudity: true, violence: false),
            analyzer: analyzer)
        let uuid = try XCTUnwrap(UUID(uuidString: "0A0B0C0D-0000-4000-8000-00000000000B"))
        let shipped = try TDFPolicyBuilder.policyJSON(attributeFQNs: fqns, classification: classification, uuid: uuid)
        XCTAssertEqual(try attributes(ofPolicy: shipped), fqns)
        // A scheme that marks with an attribute writes it after the audience, and adds nothing else.
        let nudity = "https://example.com/attr/shows/value/nudity"
        let scheme = ContentMarkingScheme(attributePrefixes: ["https://example.com/attr/shows/value/"]) { checked in
            ContentMarking(attributeFQNs: checked.flaggedInOrder.map { "https://example.com/attr/shows/value/\($0.rawValue)" })
        }
        let marked = String(
            decoding: try TDFPolicyBuilder.policyJSON(attributeFQNs: fqns, classification: classification, scheme: scheme,
                                                      uuid: uuid),
            as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        XCTAssertEqual(
            marked,
            #"{"body":{"dataAttributes":[{"attribute":"\#(officialFQN)"},{"attribute":"\#(nudity)"}],"dissem":[]},"uuid":"0a0b0c0d-0000-4000-8000-00000000000b"}"#)
        XCTAssertTrue(CatalogAudience.permitsRecordingAudience(fqns, account: sub, everyoneAudience: true))
        for beside in [creatorFQN, CatalogFixtures.purchaseFQN, campaignFQN] {
            XCTAssertFalse(CatalogAudience.permitsRecordingAudience(fqns + [beside], account: sub, everyoneAudience: true),
                           "never \(beside) beside it")
        }
    }

    /// The attributes of a policy's body, in order.
    private func attributes(ofPolicy json: Data) throws -> [String] {
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let body = try XCTUnwrap(policy["body"] as? [String: Any])
        return try XCTUnwrap(body["dataAttributes"] as? [[String: String]]).compactMap { $0["attribute"] }
    }

    // MARK: - The refusals

    func testARecordingThatLacksTheOfficialAttributeIsItsOwnPublishError() {
        for listed in [false, true] {
            let refusal = CatalogTagError.recordingLacksEveryoneAttribute(title: "First take", listed: listed)
            let error = IrohPublishError(catalogError: refusal)
            XCTAssertEqual(error, .recordingLacksEveryoneAttribute(title: "First take", listed: listed))
            // A title never reaches a log.
            XCTAssertEqual("\(refusal)", "recordingLacksEveryoneAttribute(listed: \(listed))")
            XCTAssertEqual("\(error)", "recordingLacksEveryoneAttribute(listed: \(listed))")
        }
    }

    func testTheNodesRefusalOfACatalogForEveryoneIsOneError() {
        // The two answers a node gives a catalog it won't take for everyone, as the catalog service reads them.
        let refusals: [(Int, String)] = [
            (403, "catalog attribute not permitted"),
            (422, "catalog policy must be one campaign or the creator attribute"),
        ]
        for (status, message) in refusals {
            let body = Data(#"{"error":"\#(message)"}"#.utf8)
            XCTAssertEqual(CatalogTagService.failure(status, body), .httpFailure(status, message))
            XCTAssertTrue(CatalogTagService.refusesEveryone(status: status, message: message, attribute: officialFQN), message)
            // The same answer to a catalog sealed for any other audience is not this refusal.
            for attribute in [campaignFQN, creatorFQN, CatalogFixtures.purchaseFQN] {
                XCTAssertFalse(CatalogTagService.refusesEveryone(status: status, message: message, attribute: attribute),
                               "\(message), \(attribute)")
            }
        }
        // Any other answer to a catalog for everyone keeps its own handling.
        let others: [(Int, String)] = [
            (403, "not entitled to catalog"), (403, "publishing not permitted"), (403, "passkey credential unknown"),
            (422, "catalog attribute not permitted"), (403, "catalog policy must be one campaign or the creator attribute"),
            (422, "invalid bundle: pointer"), (409, "seq must be greater than 7"), (500, "catalog attribute not permitted"),
        ]
        for (status, message) in others {
            XCTAssertFalse(CatalogTagService.refusesEveryone(status: status, message: message, attribute: officialFQN),
                           "\(status) \(message)")
        }

        let refusal = IrohPublishError(catalogError: CatalogTagError.everyoneNotPermitted)
        XCTAssertEqual(refusal, .everyoneNotPermitted)
        XCTAssertEqual("\(refusal)", "everyoneNotPermitted")
        XCTAssertEqual("\(CatalogTagError.everyoneNotPermitted)", "everyoneNotPermitted")
    }

    // MARK: - The catalog

    private final class PromptCount: @unchecked Sendable {
        private let lock = NSLock()
        private var prompts = 0

        var count: Int { lock.withLock { prompts } }
        func note() { lock.withLock { prompts += 1 } }
    }

    /// The creator's choice, which a test turns on and off.
    private final class Choice: @unchecked Sendable {
        private let lock = NSLock()
        private var everyone: Bool

        init(_ everyone: Bool) { self.everyone = everyone }

        var isOn: Bool {
            get { lock.withLock { everyone } }
            set { lock.withLock { everyone = newValue } }
        }
    }

    private struct Harness {
        let service: CatalogTagService
        let stub: CatalogStub
        let sealer: TestCatalogSealer
        let manifests: CatalogManifestDirectory
        let credentials: Credentials
        let prompts: PromptCount
        let everyone: Choice
        let defaults: UserDefaults
    }

    /// A service for an account whose token names `campaign`, with the choice `everyone`, whose kept manifests are
    /// `kept` under `hashA` and `hashB`. With `choice`, the service reads that store. `isEnabled` is the service's
    /// `everyoneAudience`.
    private func harness(everyone: Bool = true, campaign: String? = CatalogFixtures.campaignID,
                         kept: Data? = nil, choice: CatalogAudienceChoice? = nil, isEnabled: Bool = true,
                         usesPurchaseAttribute: Bool = false) throws -> Harness {
        let defaults = suite()
        let manifests = CatalogFixtures.manifestStore(for: self)
        let kept = kept ?? officialManifest
        for hash in [CatalogFixtures.hashA, CatalogFixtures.hashB] { try manifests.store(kept, for: hash) }
        let stub = CatalogStub(sub: sub)
        let sealer = TestCatalogSealer()
        let credentials = Credentials(token: Self.validToken, sub: sub, campaign: campaign)
        let prompts = PromptCount()
        let chosen = Choice(everyone)
        let service = Self.makeService(stub: stub, defaults: defaults, credentials: credentials, sealer: sealer,
                                       manifests: manifests, prompts: prompts, everyone: chosen, choice: choice,
                                       isEnabled: isEnabled, usesPurchaseAttribute: usesPurchaseAttribute)
        return Harness(service: service, stub: stub, sealer: sealer, manifests: manifests, credentials: credentials,
                       prompts: prompts, everyone: chosen, defaults: defaults)
    }

    /// Built outside the main actor, so the injected closures are not tied to the test's isolation.
    private nonisolated static func makeService(
        stub: CatalogStub, defaults: UserDefaults, credentials: Credentials, sealer: TestCatalogSealer,
        manifests: CatalogManifestDirectory, prompts: PromptCount, everyone: Choice, choice: CatalogAudienceChoice?,
        isEnabled: Bool, usesPurchaseAttribute: Bool
    ) -> CatalogTagService {
        CatalogTagService.test(
            stub: stub,
            assertion: { challenge, allowed in
                prompts.note()
                return try await CatalogFixtures.signingPasskey(challenge, allowed)
            },
            storage: .userDefaults(defaults), tokenProvider: { credentials.token }, subProvider: { credentials.sub },
            campaignProvider: { credentials.campaign }, usesPurchaseAttribute: usesPurchaseAttribute,
            everyoneProvider: { sub in
                if let choice { return try await choice.isEveryone(sub: sub) }
                return everyone.isOn
            },
            everyoneAudience: isEnabled,
            sealer: sealer, manifests: manifests, now: { now })
    }

    private func publication(_ contentID: String, hash: String = CatalogFixtures.hashA, title: String = "Studio session",
                             manifest: Data? = nil) -> CatalogPublication {
        CatalogFixtures.publication(contentID, hash: hash, title: title, manifest: manifest ?? officialManifest)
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

    /// What each catalog `PUT` named as its base and signed as its `seq`, in order.
    private struct Put: Equatable {
        let ifMatch: String?
        let ifNoneMatch: String?
        let seq: UInt64
    }

    private func puts(_ h: Harness) async throws -> [Put] {
        try await h.stub.requests.filter { $0.method == "PUT" }.map { request in
            Put(ifMatch: request.headers["If-Match"], ifNoneMatch: request.headers["If-None-Match"],
                seq: try request.putBody().pointer.seq)
        }
    }

    /// Two recordings listed under `attribute` at `seq`, as another device or an earlier audience published them.
    private func seed(_ h: Harness, seq: UInt64, manifest: Data, attribute: String) async throws {
        let entries = [
            try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA, title: "First take",
                                            manifest: manifest, attributeFQNs: [attribute]),
            try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB, title: "Second take",
                                            manifest: manifest, attributeFQNs: [attribute]),
        ]
        await h.stub.setPointer(seq: seq, envelope: try await CatalogFixtures.envelope(entries, attribute: attribute))
    }

    func testTheCatalogsAudienceFollowsTheChoiceAtEachUse() async throws {
        let h = try harness(everyone: false)
        let before = try await h.service.audience()
        XCTAssertEqual(before, .campaign(id: CatalogFixtures.campaignID))
        // Turned on: the official attribute, whatever campaign the token names. Read at each use.
        h.everyone.isOn = true
        let on = try await h.service.audience()
        XCTAssertEqual(on, .everyone(attribute: officialFQN))
        h.credentials.campaign = nil
        let withoutCampaign = try await h.service.audience()
        XCTAssertEqual(withoutCampaign, .everyone(attribute: officialFQN))
        h.credentials.campaign = "campaign-1"
        let badCampaign = try await h.service.audience()
        XCTAssertEqual(badCampaign, .everyone(attribute: officialFQN), "a campaign id that is not numeric is not read")
        // Turned off again: the rule without the choice.
        h.everyone.isOn = false
        await expect(.noAudience) { _ = try await h.service.audience() }
        h.credentials.campaign = CatalogFixtures.campaignID
        let after = try await h.service.audience()
        XCTAssertEqual(after, .campaign(id: CatalogFixtures.campaignID))

        // A `sub` that can have no official attribute has no audience, and nothing is requested for a listing. A
        // removal needs no audience: it keeps the envelope's attribute.
        h.everyone.isOn = true
        h.credentials.sub = "arkavo:\(sub)"
        await expect(.noAudience) { try await h.service.upsert(self.publication("rec-a")) }
        let requests = await h.stub.requests.count
        XCTAssertEqual(requests, 0)
        await assertNothingSigned(h)
    }

    func testASwitchOfAudienceThroughRemovingAllKeepsCountingTheSeqFromTheLivePointer() async throws {
        // A catalog another audience published, at seq 7 on the node; this device has no record of any seq. The token
        // names a campaign now, so the catalog's recordings, protected for the creator's own account, must go first.
        let h = try harness(everyone: false, kept: CatalogFixtures.creatorManifest)
        try await seed(h, seq: 7, manifest: CatalogFixtures.creatorManifest, attribute: creatorFQN)
        let seqs = CatalogSeqStore(storage: .userDefaults(h.defaults), key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        XCTAssertNil(seqs.highest(sub: sub), "no local record of the catalog")

        // Removing all: the emptied catalog keeps its pointer, one above the live one.
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [creatorFQN])
        // The first listing of the emptied catalog, for the other audience; then a removal and another listing.
        let tiered = CatalogFixtures.recordingManifest
        try await h.service.upsert(publication("rec-c", hash: CatalogFixtures.hashC, manifest: tiered))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [campaignFQN])
        try await h.service.remove(contentID: "rec-c")
        try await h.service.upsert(publication("rec-d", hash: hashD, manifest: tiered))

        let sent = try await puts(h)
        XCTAssertEqual(sent, [
            Put(ifMatch: "\"7\"", ifNoneMatch: nil, seq: 8),
            Put(ifMatch: "\"8\"", ifNoneMatch: nil, seq: 9),
            Put(ifMatch: "\"9\"", ifNoneMatch: nil, seq: 10),
            Put(ifMatch: "\"10\"", ifNoneMatch: nil, seq: 11),
        ], "each seq is the live pointer's and one: never 1 again, never one used before")
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 11)
        XCTAssertEqual(seqs.highest(sub: sub), 11)

        // A removal that changes nothing signs nothing and uses no seq.
        try await h.service.remove(contentID: "rec-c")
        let after = try await puts(h)
        XCTAssertEqual(after.count, 4)
        XCTAssertEqual(seqs.highest(sub: sub), 11)
    }

    // MARK: - Who the stored catalog is for

    /// Nothing was asked of the person or of the KAS.
    private func assertNothingOpened(_ h: Harness, _ context: String, line: UInt = #line) {
        XCTAssertEqual(h.prompts.count, 0, "\(context): prompted", line: line)
        XCTAssertEqual(h.sealer.opens.count + h.sealer.bulkOpens.count, 0, "\(context): opened at the KAS", line: line)
        XCTAssertEqual(h.sealer.seals.count, 0, "\(context): sealed", line: line)
    }

    func testTheStoredAudienceIsReadWithNoPromptAndNothingOpened() async throws {
        let h = try harness()
        let none = try await h.service.storedAudience()
        XCTAssertEqual(none, .noCatalog)
        let firstRead = await h.stub.requests.map(\.line)
        XCTAssertEqual(firstRead, ["GET /v2/catalogs/\(sub)"], "with no catalog there is no envelope to fetch")

        let cases: [(String, CatalogAudience)] = [
            (officialFQN, .everyone(attribute: officialFQN)),
            (campaignFQN, .campaign(id: CatalogFixtures.campaignID)),
            (CatalogFixtures.purchaseFQN, .purchase(attribute: CatalogFixtures.purchaseFQN)),
            (creatorFQN, .creator(attribute: creatorFQN)),
        ]
        for (index, (attribute, expected)) in cases.enumerated() {
            let envelope = try await CatalogFixtures.envelope([], attribute: attribute)
            await h.stub.setPointer(seq: UInt64(index + 1), envelope: envelope)
            let before = await h.stub.requests.count
            let stored = try await h.service.storedAudience()
            XCTAssertEqual(stored, .sealed(expected), attribute)
            let requests = await Array(h.stub.requests.dropFirst(before))
            XCTAssertEqual(requests.map(\.line),
                           ["GET /v2/catalogs/\(sub)", "GET /catalog-documents/\(CatalogStub.hash(envelope))"], attribute)
            XCTAssertEqual(requests.map { $0.headers["Authorization"] }, ["Bearer \(Self.validToken)", nil],
                           "\(attribute): the envelope is fetched by hash, with no token")
        }

        // An envelope for another account's attribute, or for one no catalog is sealed under, is none of them.
        for (index, attribute) in [CatalogEnvelope.officialAttributePrefix + TestTokens.owner,
                                   CatalogEnvelope.creatorAttribute(subject: TestTokens.owner), CatalogFixtures.tierFQN,
                                   "https://example.com/attr/a/value/b"].enumerated() {
            await h.stub.setPointer(seq: UInt64(9 + index), envelope: try await CatalogFixtures.envelope([], attribute: attribute))
            let stored = try await h.service.storedAudience()
            XCTAssertEqual(stored, .unrecognized, attribute)
        }
        assertNothingOpened(h, "stored")
    }

    func testTheStoredAudienceIsNotTheOneAListingWouldBeFor() async throws {
        // The catalog is for everyone, and the choice is off here: a listing would be for the campaign.
        let h = try harness(everyone: false)
        try await seed(h, seq: 2, manifest: officialManifest, attribute: officialFQN)
        let stored = try await h.service.storedAudience()
        XCTAssertEqual(stored, .sealed(.everyone(attribute: officialFQN)))
        let before = await h.stub.requests.count
        var next = try await h.service.audience()
        XCTAssertEqual(next, .campaign(id: CatalogFixtures.campaignID))
        // The other way round: for everyone from the next listing on, while the stored one is still the campaign's.
        h.everyone.isOn = true
        next = try await h.service.audience()
        XCTAssertEqual(next, .everyone(attribute: officialFQN))
        h.everyone.isOn = false
        h.credentials.campaign = nil
        next = try await h.service.audience()
        XCTAssertEqual(next, .creator(attribute: creatorFQN))
        let requests = await h.stub.requests.count
        XCTAssertEqual(requests, before, "what a listing would be for is known without asking the node")

        let purchasing = try harness(everyone: false, campaign: nil, usesPurchaseAttribute: true)
        next = try await purchasing.service.audience()
        XCTAssertEqual(next, .purchase(attribute: CatalogFixtures.purchaseFQN))
        try await seed(purchasing, seq: 2, manifest: CatalogFixtures.recordingManifest, attribute: campaignFQN)
        let campaigns = try await purchasing.service.storedAudience()
        XCTAssertEqual(campaigns, .sealed(.campaign(id: CatalogFixtures.campaignID)))
        assertNothingOpened(h, "stored for everyone")
        assertNothingOpened(purchasing, "stored for the campaign")
    }

    func testTheStoredAudienceNeedsASignInAndAnEnvelopeThatFitsItsPointer() async throws {
        let h = try harness()
        try await seed(h, seq: 2, manifest: officialManifest, attribute: officialFQN)
        for (token, expected) in [(nil, CatalogTagError.notAuthenticated),
                                  (TestTokens.token(sub: sub, exp: UInt32(Self.now.timeIntervalSince1970)), .tokenExpired)]
            as [(String?, CatalogTagError)] {
            h.credentials.token = token
            await expect(expected) { _ = try await h.service.storedAudience() }
        }
        let requests = await h.stub.requests.count
        XCTAssertEqual(requests, 0, "nothing is read")

        h.credentials.token = Self.validToken
        await h.stub.setV2Response(status: 403, body: Data(#"{"error":"not entitled to catalog"}"#.utf8))
        await expect(.notEntitledToCatalog) { _ = try await h.service.storedAudience() }
        await h.stub.clearV2Response()
        // Bytes that aren't the ones the pointer names say nothing of who the catalog is for.
        let other = try await CatalogFixtures.envelope([], attribute: campaignFQN)
        let pointer = await h.stub.v2Pointer
        await h.stub.storeDocument(other, hash: try XCTUnwrap(pointer).catalogHash)
        await expect(.catalogUnreadable) { _ = try await h.service.storedAudience() }
        assertNothingOpened(h, "refused")
    }

    // MARK: - The catalog, through the check of the official attribute
    //
    // Each test below publishes or re-seals an envelope under the official attribute through the real
    // `CatalogPublicationCheck`, which accepts it only where `CatalogEnvelope.isEnvelopeAttribute` does.

    func testWithTheChoiceOnTheEnvelopeAndEveryEntryCarryTheOfficialAttribute() async throws {
        // The token names a campaign: the choice outranks it.
        let h = try harness()

        try await h.service.upsert(publication("rec-a"))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN], "one attribute: not the campaign's, not the creator's own")
        let first = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(first.entries.map(\.contentID), ["rec-a"])
        let metadata = try await CatalogFixtures.metadata(of: try XCTUnwrap(first.entries.first))
        XCTAssertEqual(metadata.attributeFQNs, [officialFQN], "the listed recording carries the envelope's attribute")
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
            XCTAssertEqual(try CatalogFixtures.attributes(of: seal.ztdf), [officialFQN])
        }
    }

    func testARecordingProtectedForAnotherAudienceMustBeProtectedAgainBeforeItIsListed() async throws {
        let h = try harness()
        // Protected for the campaign's tiers, for the creator's own account, and for the purchase attribute.
        let others: [(String, Data)] = [
            ("Tiered take", CatalogFixtures.recordingManifest), ("Owner take", CatalogFixtures.creatorManifest),
            ("Bought take", CatalogFixtures.purchaseManifest),
        ]
        for (title, manifest) in others {
            await expect(.recordingLacksEveryoneAttribute(title: title), title) {
                try await h.service.upsert(self.publication("rec-a", title: title, manifest: manifest))
            }
        }
        await assertNothingSigned(h)
        let stored = try await h.stub.currentCatalog()
        XCTAssertNil(stored, "nothing was published")
        XCTAssertTrue(h.sealer.envelopeSeals.allSatisfy { (try? CatalogFixtures.attributes(of: $0.ztdf)) == [officialFQN] },
                      "no other attribute is ever put on the envelope to make the listing fit")

        // Protected again, it is listed.
        try await h.service.upsert(publication("rec-a", title: "Tiered take"))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN])
        let listed = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(listed.entries.map(\.contentID), ["rec-a"])
    }

    func testACampaignsCatalogIsSwitchedToEveryoneByRemovingItsRecordings() async throws {
        // Two recordings published for the campaign; then the creator chooses everyone on Arkavo.
        let h = try harness(kept: CatalogFixtures.recordingManifest)
        try await seed(h, seq: 2, manifest: CatalogFixtures.recordingManifest, attribute: campaignFQN)

        // A recording protected for everyone: the envelope would be sealed for the official attribute, which the
        // listed recordings lack. Refused before any prompt, naming the first of them as listed. Nothing is replaced
        // in bulk.
        let fresh = publication("rec-c", hash: CatalogFixtures.hashC, title: "New take")
        await expect(.recordingLacksEveryoneAttribute(title: "First take", listed: true), "publish") {
            try await h.service.upsert(fresh)
        }
        let reprotected = publication("rec-a", hash: CatalogFixtures.hashC, title: "First take")
        await expect(.recordingLacksEveryoneAttribute(title: "Second take", listed: true), "update") {
            try await h.service.upsert(reprotected)
        }
        await assertNothingSigned(h)
        let untouched = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(untouched.entries.map(\.contentID), ["rec-a", "rec-b"], "no entry is dropped")

        // A removal keeps the attribute the envelope has: the campaign's.
        try await h.service.remove(contentID: "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [campaignFQN], "a removal never re-seals for another audience")
        try await h.service.remove(contentID: "rec-b")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [campaignFQN])

        // With nothing of the campaign's listed, the next listing seals for everyone.
        try await h.service.upsert(fresh)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN])
        let listed = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(listed.entries.map(\.contentID), ["rec-c"])
    }

    func testARemovalKeepsTheOfficialAttributeWhateverTheChoiceIs() async throws {
        let own = try await CatalogFixtures.envelope([], attribute: officialFQN)
        XCTAssertEqual(CatalogTagService.envelopeAttribute(of: own, owner: sub), officialFQN)
        // Another account's official attribute is not this catalog's.
        let foreign = try await CatalogFixtures.envelope([], attribute: CatalogEnvelope.officialAttributePrefix + TestTokens.owner)
        XCTAssertNil(CatalogTagService.envelopeAttribute(of: foreign, owner: sub))

        // A catalog sealed for everyone, and the choice is off on this device while the token names a campaign: a
        // listing is for the campaign, which the listed recordings lack, and a removal never falls back to it.
        let h = try harness(everyone: false)
        try await seed(h, seq: 2, manifest: officialManifest, attribute: officialFQN)
        let tiered = publication("rec-c", hash: CatalogFixtures.hashC, title: "Tiered take",
                                 manifest: CatalogFixtures.recordingManifest)
        await expect(.recordingLacksCampaign(title: "First take", listed: true)) { try await h.service.upsert(tiered) }
        await assertNothingSigned(h)
        let offAudience = try await h.service.audience()
        XCTAssertEqual(offAudience, .campaign(id: CatalogFixtures.campaignID))

        try await h.service.remove(contentID: "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN], "a removal keeps the envelope's attribute, never the campaign's")
        let afterRemoval = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(afterRemoval.entries.map(\.contentID), ["rec-b"])
        // With the choice on it keeps it too.
        h.everyone.isOn = true
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN], "and so does removing all")
        let emptied = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertTrue(emptied.entries.isEmpty)

        // Switched back, the emptied catalog takes the campaign's recording under the campaign.
        h.everyone.isOn = false
        try await h.service.upsert(tiered)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [campaignFQN])
    }

    // MARK: - While it is off
    //
    // These tests give the service `everyoneAudience` off, and check that no listing is sealed under an official
    // attribute whatever the choice, the permission or the catalog already on the node say.

    /// Every envelope `h` sealed, by its attribute list.
    private func sealedAttributes(_ h: Harness) throws -> [[String]] {
        try h.sealer.envelopeSeals.map { try CatalogFixtures.attributes(of: $0.ztdf) }
    }

    func testWhileItIsOffNoRecordingAndNoEnvelopeIsForEveryone() {
        for isEnabled in [false, true] {
            XCTAssertEqual(CatalogAudience.permitsRecordingAudience([officialFQN], account: sub, everyoneAudience: isEnabled),
                           isEnabled)
            XCTAssertEqual(CatalogAudience.permitsEnvelopeAttribute(officialFQN, owner: sub, everyoneAudience: isEnabled),
                           isEnabled)
            XCTAssertFalse(CatalogAudience.permitsRecordingAudience([officialFQN], account: TestTokens.owner,
                                                                    everyoneAudience: isEnabled),
                           "another account's official attribute, never")
            XCTAssertFalse(CatalogAudience.permitsEnvelopeAttribute(
                CatalogEnvelope.officialAttributePrefix + TestTokens.owner, owner: sub, everyoneAudience: isEnabled))
        }
    }

    func testWhileItIsOffTheCatalogIsForTheAccountsAudienceWhateverIsStored() async throws {
        // A choice stored on this device while it was on, for an account the permission allows.
        let asks = Asks()
        let permissive = EveryoneAudiencePermission { asked in
            asks.note(asked)
            return .permitted
        }
        let defaults = suite()
        let stored = CatalogAudienceChoice(storage: .userDefaults(defaults), key: TestKeys.everyone, permission: permissive)
        stored.setChosen(true, sub: sub)
        let offered = await stored.isOffered(sub: sub)
        XCTAssertFalse(offered)
        let everyone = try await stored.isEveryone(sub: sub)
        XCTAssertFalse(everyone, "the stored choice counts for nothing")
        // A choice that would answer yes, given to a service with everyone on Arkavo off: the service never asks it.
        let wouldAnswer = CatalogAudienceChoice(storage: .userDefaults(defaults), key: TestKeys.everyone, permission: permissive,
                                                isEnabled: true)

        // With a campaign, the campaign; without one, the account's purchase attribute.
        let cases: [(campaign: String?, attribute: String, manifest: Data, lacks: CatalogTagError)] = [
            (CatalogFixtures.campaignID, campaignFQN, CatalogFixtures.recordingManifest,
             .recordingLacksCampaign(title: "Everyone take")),
            (nil, CatalogFixtures.purchaseFQN, CatalogFixtures.purchaseManifest,
             .recordingLacksPurchaseAttribute(title: "Everyone take")),
        ]
        for c in cases {
            let label = c.campaign ?? "no campaign"
            for choice in [stored, wouldAnswer] {
                let h = try harness(campaign: c.campaign, kept: c.manifest, choice: choice, isEnabled: false,
                                    usesPurchaseAttribute: true)
                let audience = try await h.service.audience()
                XCTAssertEqual(audience, CatalogAudience.resolve(campaignID: c.campaign, subject: sub,
                                                                 usesPurchaseAttribute: true), label)
                XCTAssertEqual(audience.attribute, c.attribute, label)
                try await h.service.upsert(publication("rec-a", title: "Own take", manifest: c.manifest))
                XCTAssertEqual(try lastEnvelopeAttributes(h), [c.attribute], label)

                // A recording protected for everyone is not listed.
                await expect(c.lacks, label) {
                    try await h.service.upsert(self.publication("rec-b", hash: CatalogFixtures.hashB, title: "Everyone take"))
                }
                XCTAssertEqual(h.prompts.count, 1, "\(label): refused before any prompt")
                XCTAssertFalse(try sealedAttributes(h).contains([officialFQN]), "\(label): nothing is sealed for everyone")
            }
        }
        XCTAssertEqual(asks.all, [], "the permission is never asked while the choice is off")
        XCTAssertTrue(stored.isChosen(sub: sub), "the stored choice is not read, and not forgotten")
    }

    func testWhileItIsOffACatalogSealedForEveryoneCanStillBeTakenDown() async throws {
        // A catalog published for everyone while it was on. The token names a campaign, and the choice would say yes if
        // asked.
        let h = try harness(everyone: true, isEnabled: false)
        try await seed(h, seq: 2, manifest: officialManifest, attribute: officialFQN)
        let seeded = await h.stub.currentEnvelope
        XCTAssertEqual(CatalogTagService.envelopeAttribute(of: seeded, owner: sub), officialFQN,
                       "the node's catalog is sealed for everyone")

        // Taking content down never depends on it: a removal keeps the attribute the envelope has, as it keeps any other
        // of the account's, and the entry it keeps still carries it.
        try await h.service.remove(contentID: "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN], "a removal never re-seals for another audience")
        let afterRemoval = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(afterRemoval.entries.map(\.contentID), ["rec-b"])

        // A listing is held to it: it seals for the campaign, which the entry for everyone lacks, so it is
        // refused before any prompt. Nothing a listing seals is for everyone.
        let sealsBefore = h.sealer.envelopeSeals.count
        let tiered = publication("rec-c", hash: CatalogFixtures.hashC, title: "Tiered take",
                                 manifest: CatalogFixtures.recordingManifest)
        await expect(.recordingLacksCampaign(title: "Second take", listed: true)) { try await h.service.upsert(tiered) }
        XCTAssertEqual(h.prompts.count, 1, "the removal's prompt alone")
        XCTAssertFalse(try sealedAttributes(h)[sealsBefore...].contains([officialFQN]))

        // Removing all empties it, still under its attribute; the campaign's recording is then listed under the
        // campaign.
        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN])
        let emptied = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertTrue(emptied.entries.isEmpty)
        let sealsBeforeListing = h.sealer.envelopeSeals.count
        try await h.service.upsert(tiered)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [campaignFQN])
        XCTAssertFalse(try sealedAttributes(h)[sealsBeforeListing...].contains([officialFQN]))
    }

    func testWhileItIsOffTheLastEntryForEveryoneIsRemovedUnderItsOwnAttribute() async throws {
        // A catalog for everyone holding one recording; the token names no campaign.
        let h = try harness(everyone: true, campaign: nil, isEnabled: false, usesPurchaseAttribute: true)
        let only = [try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA, title: "First take",
                                                    manifest: officialManifest, attributeFQNs: [officialFQN])]
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(only, attribute: officialFQN))

        // The node's refusal of the removal keeps the generic handling: `everyoneNotPermitted` is about a choice that is
        // offered to no one while it is off.
        await h.stub.failV2Puts(status: 403, error: "catalog attribute not permitted", times: 1)
        await expect(.httpFailure(403, "catalog attribute not permitted")) {
            try await h.service.remove(contentID: "rec-a")
        }
        // Sent again, it goes through, under the attribute the envelope has.
        try await h.service.remove(contentID: "rec-a")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN])
        let emptied = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertTrue(emptied.entries.isEmpty)
        // Emptied, the next listing is for the account's purchase attribute.
        try await h.service.upsert(publication("rec-b", hash: CatalogFixtures.hashB, title: "Own take",
                                               manifest: CatalogFixtures.purchaseManifest))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.purchaseFQN])
    }

    func testOnlyAListingIsHeldToWhetherItIsOn() {
        let other = CatalogEnvelope.officialAttributePrefix + TestTokens.owner
        // A removal is sealed and sent under any of the account's own attributes, on or off.
        for isEnabled in [false, true] {
            for attribute in [officialFQN, creatorFQN, CatalogFixtures.purchaseFQN, campaignFQN] {
                XCTAssertTrue(CatalogTagService.permitsSeal(attribute, owner: sub, isRemoval: true, everyoneAudience: isEnabled),
                              "\(attribute), \(isEnabled)")
            }
            XCTAssertFalse(CatalogTagService.permitsSeal(other, owner: sub, isRemoval: true, everyoneAudience: isEnabled),
                           "never another account's")
            XCTAssertFalse(CatalogTagService.permitsSeal(other, owner: sub, isRemoval: false, everyoneAudience: isEnabled))
        }
        // A listing under an official attribute only while it is on.
        XCTAssertFalse(CatalogTagService.permitsSeal(officialFQN, owner: sub, isRemoval: false, everyoneAudience: false))
        XCTAssertTrue(CatalogTagService.permitsSeal(officialFQN, owner: sub, isRemoval: false, everyoneAudience: true))
        XCTAssertTrue(CatalogTagService.permitsSeal(campaignFQN, owner: sub, isRemoval: false, everyoneAudience: false))
        XCTAssertTrue(CatalogChange.list(publication("rec-a")).isListing)
        XCTAssertFalse(CatalogChange.remove(contentID: "rec-a").isListing)
        XCTAssertFalse(CatalogChange.removeAll.isListing)
    }

    func testTheNodesRefusalAtThePutIsEveryoneNotPermitted() async throws {
        let refusals: [(Int, String)] = [
            (403, "catalog attribute not permitted"),
            (422, "catalog policy must be one campaign or the creator attribute"),
        ]
        for (status, message) in refusals {
            let h = try harness()
            await h.stub.failV2Puts(status: status, error: message, times: 1)
            await expect(.everyoneNotPermitted, message) { try await h.service.upsert(self.publication("rec-a")) }
            let stored = try await h.stub.currentCatalog()
            XCTAssertNil(stored, "\(message): the catalog wasn't changed")
            XCTAssertEqual(h.prompts.count, 1, "\(message): signed once, and not signed again for the same refusal")

            // The same answers to a catalog sealed for the campaign keep their own handling.
            let campaigns = try harness(everyone: false, kept: CatalogFixtures.recordingManifest)
            await campaigns.stub.failV2Puts(status: status, error: message, times: 1)
            await expect(.httpFailure(status, message), message) {
                try await campaigns.service.upsert(self.publication("rec-a", manifest: CatalogFixtures.recordingManifest))
            }
        }
    }

    func testAKeptListingIsPreparedAgainWhenTheChoiceChanges() async throws {
        // A listing sealed for the campaign is kept; the creator turns the choice on before it is committed.
        let h = try harness(everyone: false, kept: CatalogFixtures.recordingManifest)
        let tiered = publication("rec-a", title: "Tiered take", manifest: CatalogFixtures.recordingManifest)
        let prepared = try await h.service.prepare(.list(tiered), beforeSigning: { _ in })
        XCTAssertEqual(try lastEnvelopeAttributes(h), [campaignFQN])
        h.everyone.isOn = true
        // Never sent as it is: prepared again for everyone, where the recording lacks the attribute.
        await expect(.recordingLacksEveryoneAttribute(title: "Tiered take")) { try await h.service.commit(prepared) }
        let puts = await h.stub.requests.filter { $0.method == "PUT" }.count
        XCTAssertEqual(puts, 0, "the campaign's envelope is not sent under the other audience")
        // With the first audience back, the kept update commits without a new signature.
        h.everyone.isOn = false
        try await h.service.commit(prepared)
        let listed = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(listed.entries.map(\.contentID), ["rec-a"])
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testASwitchToEveryoneThroughRemovingAllKeepsCountingTheSeqFromTheLivePointer() async throws {
        // The campaign's catalog, at seq 7 on the node; this device has no record of any seq. The creator chooses
        // everyone on Arkavo, removes every recording, and publishes ones protected for everyone.
        let h = try harness(kept: CatalogFixtures.recordingManifest)
        try await seed(h, seq: 7, manifest: CatalogFixtures.recordingManifest, attribute: campaignFQN)
        let seqs = CatalogSeqStore(storage: .userDefaults(h.defaults), key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        XCTAssertNil(seqs.highest(sub: sub), "no local record of the catalog")

        let cleared = try await h.service.removeAll()
        XCTAssertTrue(cleared)
        XCTAssertEqual(try lastEnvelopeAttributes(h), [campaignFQN], "emptied under the attribute it had")
        // The first listing of the emptied catalog seals for everyone, one seq above the emptied pointer.
        try await h.service.upsert(publication("rec-c", hash: CatalogFixtures.hashC))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [officialFQN])
        try await h.service.upsert(publication("rec-d", hash: hashD))
        try await h.service.remove(contentID: "rec-c")

        let sent = try await puts(h)
        XCTAssertEqual(sent, [
            Put(ifMatch: "\"7\"", ifNoneMatch: nil, seq: 8),
            Put(ifMatch: "\"8\"", ifNoneMatch: nil, seq: 9),
            Put(ifMatch: "\"9\"", ifNoneMatch: nil, seq: 10),
            Put(ifMatch: "\"10\"", ifNoneMatch: nil, seq: 11),
        ], "each seq is the live pointer's and one: the switch never restarts or reuses one")
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 11)
        XCTAssertEqual(seqs.highest(sub: sub), 11)
        let listed = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(listed.entries.map(\.contentID), ["rec-d"])
    }
}

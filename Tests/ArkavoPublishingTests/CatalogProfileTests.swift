import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// `CatalogChange.setProfile`: the profile goes through the same merge, checks, seal, prompt and commit as a listing, and
/// nothing else of the catalog changes with it. The catalog cycle runs against the stub node, a passkey that signs real
/// assertions and a sealer that writes real ZTDFs. No network.
@MainActor
final class CatalogProfileTests: XCTestCase {
    private let sub = CatalogFixtures.sub
    private let official = CatalogEnvelope.officialAttribute(subject: CatalogFixtures.sub)
    /// 2026-10-19T01:02:03Z.
    private nonisolated static let now = Date(timeIntervalSince1970: 1_792_371_723)
    private nonisolated static let validToken = TestTokens.token(sub: TestTokens.sub, exp: 1_792_371_723 + 3600)

    // MARK: - The harness

    /// What the creator and the token say now, and the passkey prompts so far.
    private final class Account: @unchecked Sendable {
        private let lock = NSLock()
        private var lockedEveryone = false
        private var lockedPrompts = 0

        var everyone: Bool {
            get { lock.withLock { lockedEveryone } }
            set { lock.withLock { lockedEveryone = newValue } }
        }
        var prompts: Int { lock.withLock { lockedPrompts } }
        func prompted() { lock.withLock { lockedPrompts += 1 } }
    }

    private struct Harness {
        let service: CatalogTagService
        let stub: CatalogStub
        let sealer: TestCatalogSealer
        let account: Account
    }

    /// A service for an account with the fixture campaign, with the fixture manifests kept. `everyoneAudience`: the
    /// creator may choose everyone on Arkavo.
    private func harness(everyoneAudience: Bool = false) -> Harness {
        let stub = CatalogStub(sub: sub)
        let sealer = TestCatalogSealer()
        let account = Account()
        let service = Self.makeService(stub: stub, defaults: ThrowawayDefaults.make(for: self), sealer: sealer,
                                       manifests: CatalogFixtures.manifestStore(for: self).seeded(), account: account,
                                       everyoneAudience: everyoneAudience)
        return Harness(service: service, stub: stub, sealer: sealer, account: account)
    }

    /// Built outside the main actor, so the injected closures are not tied to the test's isolation.
    private nonisolated static func makeService(
        stub: CatalogStub, defaults: UserDefaults, sealer: TestCatalogSealer, manifests: CatalogManifestDirectory,
        account: Account, everyoneAudience: Bool
    ) -> CatalogTagService {
        CatalogTagService.test(
            stub: stub,
            assertion: { challenge, allowed in
                account.prompted()
                return try await CatalogFixtures.signingPasskey(challenge, allowed)
            },
            storage: .userDefaults(defaults), tokenProvider: { validToken }, subProvider: { CatalogFixtures.sub },
            everyoneProvider: { _ in account.everyone }, everyoneAudience: everyoneAudience,
            sealer: sealer, manifests: manifests, now: { now })
    }

    /// Prepares and commits, as an app does: over the stored profile, or over `basis`.
    private func set(_ profile: AccountProfile?, basedOn basis: AccountProfileField? = nil, _ h: Harness,
                     requiredStoredAudience: Set<StoredCatalogAudience.Kind>? = nil,
                     requiredNewAudience: Set<CatalogAudience.Kind>? = nil) async throws {
        try await h.service.commit(try await prepare(profile, basedOn: basis, h, requiredStoredAudience: requiredStoredAudience,
                                                     requiredNewAudience: requiredNewAudience))
    }

    private func prepare(_ profile: AccountProfile?, basedOn basis: AccountProfileField? = nil, _ h: Harness,
                         requiredStoredAudience: Set<StoredCatalogAudience.Kind>? = nil,
                         requiredNewAudience: Set<CatalogAudience.Kind>? = nil) async throws -> PreparedCatalogUpdate {
        var stored = AccountProfileField.absent
        if basis == nil, await h.stub.currentEnvelope != nil { stored = try await self.stored(h).catalog.profile }
        return try await h.service.prepare(.setProfile(profile, basedOn: basis ?? stored), for: CatalogFixtures.sub,
                                           requiredStoredAudience: requiredStoredAudience,
                                           requiredNewAudience: requiredNewAudience, beforeSigning: { _ in })
    }

    /// Seeds the document of `catalog`, with `change` made to its JSON.
    @discardableResult
    private func seed(_ h: Harness, seq: UInt64 = 2, _ catalog: ArkavoCatalog.CreatorCatalog,
                      attribute: String = CatalogFixtures.campaignFQN,
                      _ change: (inout [String: Any]) throws -> Void = { _ in }) async throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: catalog.encoded()) as? [String: Any])
        try change(&root)
        let document = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        let envelope = try await CatalogFixtures.envelope(document: document, attribute: attribute)
        await h.stub.setPointer(seq: seq, envelope: envelope)
        return envelope
    }

    private func catalog(_ contentIDs: [String], profile: AccountProfile? = nil,
                         manifest: Data = CatalogFixtures.recordingManifest,
                         attributes: [String] = [CatalogFixtures.campaignFQN]) async throws -> ArkavoCatalog.CreatorCatalog {
        var entries: [ArkavoCatalog.CreatorCatalog.Entry] = []
        for contentID in contentIDs {
            entries.append(try await CatalogFixtures.entry(contentID, manifest: manifest, attributeFQNs: attributes))
        }
        var catalog = ArkavoCatalog.CreatorCatalog(owner: sub, entries: entries)
        try catalog.setProfile(profile)
        return catalog
    }

    /// The catalog the stored pointer's envelope holds, and the attribute it is sealed under.
    private func stored(_ h: Harness) async throws -> (catalog: ArkavoCatalog.CreatorCatalog, attribute: String?) {
        let envelope = try unwrapped(await h.stub.currentEnvelope)
        let document = try await CatalogTestKAS.plaintext(of: envelope)
        return (try .decode(document, owner: sub), CatalogTagService.envelopeAttribute(of: envelope, owner: sub))
    }

    private func puts(_ h: Harness) async -> [CatalogStub.Request] { await h.stub.requests.filter { $0.method == "PUT" } }

    private func expect(_ expected: CatalogTagError, _ context: String = "", file: StaticString = #filePath,
                        line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(context): expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CatalogTagError, expected, "\(context): \(error)", file: file, line: line)
        }
    }

    /// Nothing was sealed, signed or sent, and the stored envelope is still `envelope`.
    private func assertUntouched(_ h: Harness, _ envelope: Data?, _ context: String = "", file: StaticString = #filePath,
                                 line: UInt = #line) async {
        XCTAssertTrue(h.sealer.seals.isEmpty, "\(context): sealed", file: file, line: line)
        XCTAssertEqual(h.account.prompts, 0, "\(context): prompted", file: file, line: line)
        let sent = await puts(h).count
        XCTAssertEqual(sent, 0, "\(context): sent", file: file, line: line)
        let current = await h.stub.currentEnvelope
        XCTAssertEqual(current, envelope, "\(context): changed", file: file, line: line)
    }

    // MARK: - Setting, changing and removing it

    func testAProfileIsSetChangedAndRemovedAndNothingElseChanges() async throws {
        let h = harness()
        let original = try await catalog(["rec-a", "rec-b"])
        try await seed(h, original) { $0["example"] = ["kept": true] }

        try await set(AccountProfile(description: "Films about bridges."), h)
        var now = try await stored(h)
        XCTAssertEqual(now.catalog.profile.value?.description, "Films about bridges.")
        XCTAssertEqual(now.catalog.entries, original.entries, "every entry byte for byte")
        XCTAssertEqual(now.catalog.unknownKeys, ["example"])
        XCTAssertEqual(now.attribute, CatalogFixtures.campaignFQN)
        XCTAssertEqual(h.sealer.seals.count, 1, "the envelope alone is sealed, no entry's metadata")

        // Read, changed and set again, as an editor does.
        let live = try await h.service.readLiveCatalog()
        var profile = try XCTUnwrap(live.profile.value)
        profile.description = "Films about tunnels."
        try await set(profile, h)
        now = try await stored(h)
        XCTAssertEqual(now.catalog.profile.value?.description, "Films about tunnels.")
        XCTAssertEqual(now.catalog.entries, original.entries)

        // The same again changes nothing: no prompt, no PUT.
        try await set(profile, h)
        XCTAssertEqual(h.account.prompts, 2)

        try await set(nil, h)
        now = try await stored(h)
        XCTAssertEqual(now.catalog.profile, .absent)
        XCTAssertEqual(now.catalog.entries, original.entries)
        XCTAssertEqual(now.catalog.unknownKeys, ["example"])
        try await set(nil, h)
        XCTAssertEqual(h.account.prompts, 3)
        let sent = await puts(h)
        XCTAssertEqual(sent.map { $0.headers["If-Match"] }, ["\"2\"", "\"3\"", "\"4\""])
    }

    func testAChangedProfileKeepsWhatThisVersionDoesNotKnowOfIt() async throws {
        let h = harness()
        try await seed(h, try await catalog(["rec-a"], profile: AccountProfile(description: "Films about bridges."))) {
            var profile = try XCTUnwrap($0["profile"] as? [String: Any])
            profile["example"] = "kept"
            $0["profile"] = profile
        }
        let live = try await h.service.readLiveCatalog()
        var profile = try XCTUnwrap(live.profile.value)
        profile.description = "Films about tunnels."
        try await set(profile, h)
        let now = try await stored(h).catalog.profile.value
        XCTAssertEqual(now?.description, "Films about tunnels.")
        XCTAssertEqual(now?.unknownKeys, ["example"])
    }

    // MARK: - The first catalog

    func testAProfileStartsACatalogThatListsNothing() async throws {
        let h = harness()
        // There is no profile to remove, so there is nothing to save.
        try await set(nil, h)
        await assertUntouched(h, nil, "no catalog, no profile")

        try await set(AccountProfile(description: "Films about bridges."), h, requiredStoredAudience: [.noCatalog])
        let first = try await stored(h)
        XCTAssertEqual(first.catalog.entries, [])
        XCTAssertEqual(first.catalog.profile.value?.description, "Films about bridges.")
        XCTAssertEqual(first.attribute, CatalogFixtures.campaignFQN, "the audience a listing would have")
        let envelope = try unwrapped(await h.stub.currentEnvelope)
        XCTAssertEqual(CatalogTDFManifest(ztdf: envelope)?.kasURLs, [CatalogFixtures.kasURL])
        let put = try unwrapped(await puts(h).last)
        XCTAssertEqual(put.headers["If-None-Match"], "*")
        XCTAssertNil(put.headers["If-Match"])

        // The first recording joins it.
        try await h.service.upsert(CatalogFixtures.publication("rec-a"))
        let second = try await stored(h)
        XCTAssertEqual(second.catalog.entries.map(\.contentID), ["rec-a"])
        XCTAssertEqual(second.catalog.profile.value?.description, "Films about bridges.")
    }

    func testAFirstCatalogFollowsTheAudienceAtItsCommit() async throws {
        let h = harness(everyoneAudience: true)
        let prepared = try await prepare(AccountProfile(description: "Films."), h)
        h.account.everyone = true
        try await h.service.commit(prepared)
        let attribute = try await stored(h).attribute
        XCTAssertEqual(attribute, official)
        XCTAssertEqual(h.account.prompts, 2, "sealed and signed again")
    }

    // MARK: - Who can open the catalog

    func testAProfileNeverChangesWhoCanOpenAStoredCatalog() async throws {
        // The creator chose everyone, and the catalog isn't open to them yet: a listing opens it, a profile doesn't.
        let closed = harness(everyoneAudience: true)
        closed.account.everyone = true
        try await seed(closed, try await catalog(["rec-a"]))
        try await set(AccountProfile(description: "Films."), closed)
        let stillClosed = try await stored(closed).attribute
        XCTAssertEqual(stillClosed, CatalogFixtures.campaignFQN)

        // And the other way round.
        let open = harness(everyoneAudience: true)
        let manifests = CatalogFixtures.manifestStore(for: self)
        let manifest = CatalogFixtures.recordingManifest(attributes: [official])
        try manifests.store(manifest, for: CatalogFixtures.hashA)
        let service = Self.makeService(stub: open.stub, defaults: ThrowawayDefaults.make(for: self), sealer: open.sealer,
                                       manifests: manifests, account: open.account, everyoneAudience: true)
        let opened = Harness(service: service, stub: open.stub, sealer: open.sealer, account: open.account)
        try await seed(opened, try await catalog(["rec-a"], manifest: manifest, attributes: [official]),
                       attribute: official)
        try await set(AccountProfile(description: "Films."), opened)
        let stillOpen = try await stored(opened).attribute
        XCTAssertEqual(stillOpen, official)
    }

    func testAProfileIsNotSealedForEveryoneWhileThatAudienceIsOff() async throws {
        let h = harness(everyoneAudience: false)
        let envelope = try await seed(h, try await catalog([]), attribute: official)
        await expect(.unsealable) { try await set(AccountProfile(description: "Films."), h) }
        await assertUntouched(h, envelope)
    }

    func testTheRequiredAudienceHoldsAProfileToo() async throws {
        let h = harness()
        let envelope = try await seed(h, try await catalog(["rec-a"]))
        await expect(.storedAudienceMismatch(.campaign)) {
            try await set(AccountProfile(description: "Films."), h, requiredStoredAudience: [.noCatalog, .everyone])
        }
        await assertUntouched(h, envelope)
    }

    // MARK: - What it never overwrites

    func testAStoredProfileOnlyANewerVersionReadsIsNeverReplacedOrRemoved() async throws {
        let newer: [String: Any] = ["description": "Films.", "example": "Span it.", "critical": ["example"]]
        let h = harness()
        let envelope = try await seed(h, try await catalog(["rec-a"])) { $0["profile"] = newer }
        let live = try await h.service.readLiveCatalog()
        guard case .unsupported = live.profile else { return XCTFail("the fixture's profile is meant to be unreadable") }
        // The live read opened entries; it sealed nothing.
        for profile in [AccountProfile(description: "Mine."), nil] {
            await expect(.unsupportedProfile, profile == nil ? "remove" : "replace") { try await set(profile, h) }
            await assertUntouched(h, envelope, profile == nil ? "remove" : "replace")
        }

        // A newer version saves one between the prepare and the commit: the re-run refuses too.
        let raced = harness()
        try await seed(raced, try await catalog(["rec-a"]))
        let prepared = try await prepare(AccountProfile(description: "Mine."), raced)
        let winner = try await seed(raced, seq: 7, try await catalog(["rec-a"])) { $0["profile"] = newer }
        await expect(.unsupportedProfile, "commit") { try await raced.service.commit(prepared) }
        let sent = await puts(raced).count
        XCTAssertEqual(sent, 0)
        let current = await raced.stub.currentEnvelope
        XCTAssertEqual(current, winner)
    }

    func testAConflictSetsTheProfileOnWhatTheOtherDeviceSaved() async throws {
        let h = harness()
        let before = AccountProfile(description: "Before.")
        try await seed(h, try await catalog(["rec-a"], profile: before))
        let other = try await catalog(["rec-a", "rec-x"], profile: before)
        await h.stub.raceNextV2Put(seq: 5, envelope: try await CatalogFixtures.envelope(document: other.encoded()))
        try await set(AccountProfile(description: "Mine."), h)
        let now = try await stored(h).catalog
        XCTAssertEqual(now.entries, other.entries, "the other device's recording stays")
        XCTAssertEqual(now.profile.value?.description, "Mine.")
        XCTAssertEqual(h.account.prompts, 2)
    }

    /// Another device's edit is newer than the one this edit was made to: neither is lost, and the creator decides.
    func testAnotherDevicesEditIsNotOverwritten() async throws {
        let (before, theirs, mine) = (AccountProfile(description: "Before."), AccountProfile(description: "Theirs."),
                                      AccountProfile(description: "Mine."))
        let read = try await catalog(["rec-a"], profile: before).profile
        for (context, edit, stored) in [("changed", mine, theirs), ("removed here", nil, theirs), ("removed there", mine, nil)]
            as [(String, AccountProfile?, AccountProfile?)] {
            // Before the prepare.
            let h = harness()
            let envelope = try await seed(h, try await catalog(["rec-a"], profile: stored))
            await expect(.profileChanged, context) { try await set(edit, basedOn: read, h) }
            await assertUntouched(h, envelope, context)

            // While the prompt is up, and between the commit's read and its save.
            for races in [false, true] {
                let h = harness()
                try await seed(h, try await catalog(["rec-a"], profile: before))
                let prepared = try await prepare(edit, h)
                let theirs = try await catalog(["rec-a"], profile: stored)
                let winner = try await CatalogFixtures.envelope(document: theirs.encoded())
                if races {
                    await h.stub.moveBaseBeforeNextV2Put(seq: 7, envelope: winner)
                } else {
                    await h.stub.setPointer(seq: 7, envelope: winner)
                }
                await expect(.profileChanged, "\(context), races \(races)") { try await h.service.commit(prepared) }
                let current = await h.stub.currentEnvelope
                XCTAssertEqual(current, winner, "\(context), races \(races)")
                XCTAssertEqual(h.account.prompts, 1, "\(context), races \(races)")
            }
        }
        // A catalog without one, where the edit was made to none, and the other way round.
        let h = harness()
        try await set(mine, basedOn: .absent, h)
        let gone = harness()
        await expect(.profileChanged) { try await set(mine, basedOn: read, gone) }
    }

    /// The node saved the edit and its answer was lost: the retry finds it there, and it is nobody else's.
    func testAnEditWhoseAnswerWasLostIsNoConflict() async throws {
        let h = harness()
        try await seed(h, try await catalog(["rec-a"], profile: AccountProfile(description: "Before.")))
        let prepared = try await prepare(AccountProfile(description: "Mine."), h)
        await h.stub.loseNextV2PutResponse()
        await expect(.outcomeUnknown) { try await h.service.commit(prepared) }
        try await h.service.commit(prepared)
        let now = try await stored(h).catalog
        XCTAssertEqual(now.profile.value?.description, "Mine.")
        XCTAssertEqual(h.account.prompts, 1)
    }

    // MARK: - What can't be written

    func testAProfileThatDoesNotFitIsRefusedBeforeAnythingIsSealed() async throws {
        let h = harness()
        // The document is 100 bytes short of the limit.
        let base = try await catalog(["rec-a"])
        let room = ArkavoCatalog.CreatorCatalog.maxEncodedBytes - base.encodedSize - #""example":"","#.utf8.count
        let envelope = try await seed(h, base) { $0["example"] = String(repeating: "x", count: room - 100) }
        await expect(.catalogTooLarge) { try await set(AccountProfile(description: String(repeating: "a", count: 200)), h) }
        await assertUntouched(h, envelope)
        try await set(AccountProfile(description: "Films."), h)
        let kept = try await stored(h).catalog
        XCTAssertEqual(kept.profile.value?.description, "Films.")
    }

    func testAFieldAReaderWouldDropIsRefused() async throws {
        let h = harness()
        let envelope = try await seed(h, try await catalog(["rec-a"]))
        let long = AccountProfile(description: String(repeating: "a", count: AccountProfile.maxDescriptionBytes + 1))
        await expect(.invalidProfile(.description(.tooLong))) { try await set(long, h) }
        await assertUntouched(h, envelope)
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.invalidProfile(.description(.tooLong))), .invalidProfile)
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.unsupportedProfile), .unsupportedProfile)
    }

    func testAnEntryTheNodeWouldRefuseIsNamedBeforeTheSignature() async throws {
        // As a publish is, and not let through as a removal is: the prompt would be for nothing.
        let h = harness()
        let entry = try await CatalogFixtures.entry(CatalogFixtures.otherPolicyID, hash: CatalogFixtures.hashB)
        let envelope = try await seed(h, ArkavoCatalog.CreatorCatalog(owner: sub, entries: [entry]))
        await expect(.listedEntryRefused(title: nil)) { try await set(AccountProfile(description: "Films."), h) }
        XCTAssertEqual(h.account.prompts, 0)
        let current = await h.stub.currentEnvelope
        XCTAssertEqual(current, envelope)
    }
}

import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// `requiredStoredAudience`: a change is made only onto a stored catalog for one of the audiences the caller allows, in
/// the prepare and in every merge onto a newer catalog.
@MainActor
final class RequiredStoredAudienceTests: CatalogTagServiceTestCase {
    private typealias Kind = StoredCatalogAudience.Kind

    private let officialFQN = CatalogAudience.officialAttribute(subject: CatalogFixtures.sub)!
    private var officialManifest: Data { CatalogFixtures.recordingManifest(attributes: [officialFQN]) }
    /// What an app that publishes for everyone allows.
    private let forEveryone: Set<Kind> = [.noCatalog, .everyone]

    /// The attribute of an envelope of each kind; nil for no catalog.
    private func attribute(_ kind: Kind) -> String? {
        switch kind {
        case .noCatalog: nil
        case .everyone: officialFQN
        case .campaign: CatalogFixtures.campaignFQN
        case .creator: CatalogFixtures.creatorFQN
        case .purchase: CatalogFixtures.purchaseFQN
        case .unrecognized: CatalogFixtures.tierFQN
        }
    }

    /// Stores a catalog of `kind` that lists nothing, so nothing but its audience can refuse a listing.
    private func store(_ kind: Kind, seq: UInt64 = 3, on stub: CatalogStub) async throws {
        guard let attribute = attribute(kind) else { return }
        await stub.setPointer(seq: seq, envelope: try await CatalogFixtures.envelope([], attribute: attribute))
    }

    private func prepare(_ h: Harness, requiring allowed: Set<Kind>?, _ change: CatalogChange? = nil) async throws
        -> PreparedCatalogUpdate {
        let log = h.phases
        return try await h.service.prepare(change ?? .list(publication("rec-a")), for: sub, requiredStoredAudience: allowed,
                                           requiredNewAudience: nil, beforeSigning: { _ in }, phase: { await log.append($0) })
    }

    // MARK: - The prepare

    func testEachStoredKindAgainstEachAllowedSet() async throws {
        // Every set of the six kinds.
        for stored in Kind.allCases {
            for bits in 0 ..< (1 << Kind.allCases.count) {
                let allowed = Set(Kind.allCases.enumerated().filter { bits & (1 << $0.offset) != 0 }.map(\.element))
                let context = "\(stored) stored, \(allowed) allowed"
                let h = harness()
                try await store(stored, on: h.stub)
                let kind = try await h.service.storedAudience().kind
                XCTAssertEqual(kind, stored, "the kind a caller reads is the one it is held to")
                if allowed.contains(stored) {
                    _ = try await prepare(h, requiring: allowed)
                    XCTAssertEqual(h.fake.prompts.count, 1, context)
                } else {
                    await expect(.storedAudienceMismatch(stored), context) { _ = try await prepare(h, requiring: allowed) }
                    await assertNothingSigned(h, context)
                    XCTAssertTrue(h.sealer.seals.isEmpty, "\(context): sealed")
                }
            }
        }
    }

    func testNoRequirementAllowsEveryKind() async throws {
        for stored in Kind.allCases {
            let h = harness()
            try await store(stored, on: h.stub)
            let prepared = try await prepare(h, requiring: nil)
            XCTAssertNil(prepared.requiredStoredAudience)
            try await commit(h, prepared)
            assertEqual(try await h.stub.currentCatalog()?.entries.map(\.contentID), ["rec-a"], "\(stored)")
        }
    }

    func testARemovalAndAListingThatChangeNothingAreHeldToItToo() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        for change in [CatalogChange.list(publication("rec-a")), .remove(contentID: "rec-a"), .remove(contentID: "rec-b")] {
            await expect(.storedAudienceMismatch(.campaign), "\(change.isListing)") {
                _ = try await prepare(h, requiring: forEveryone, change)
            }
        }
        await assertNothingSigned(h)
    }

    // MARK: - A catalog saved meanwhile

    func testACatalogSavedAfterThePrepareIsHeldToItAtTheCommit() async throws {
        for stored in Kind.allCases where stored != .noCatalog {
            let h = harness()
            let prepared = try await prepare(h, requiring: forEveryone)
            XCTAssertEqual(prepared.requiredStoredAudience, forEveryone)
            // Another device saves its first catalog.
            try await store(stored, seq: 1, on: h.stub)
            if forEveryone.contains(stored) {
                try await commit(h, prepared)
                XCTAssertEqual(h.fake.prompts.count, 2, "\(stored): merged onto it and signed again")
                assertEqual(await v2Puts(h).count, 1, "\(stored)")
            } else {
                let seals = h.sealer.seals.count
                for attempt in 1...2 {
                    await expect(.storedAudienceMismatch(stored), "\(stored), commit \(attempt)") {
                        try await commit(h, prepared)
                    }
                }
                XCTAssertEqual(h.fake.prompts.count, 1, "\(stored): no second prompt")
                XCTAssertEqual(h.sealer.seals.count, seals, "\(stored): nothing sealed again")
                assertEqual(await v2Puts(h).count, 0, "\(stored): nothing sent")
                XCTAssertFalse(prepared.isSpent, "\(stored)")
            }
        }
    }

    func testACatalogSavedRightBeforeThePutIsHeldToItInTheReRun() async throws {
        let h = harness()
        let prepared = try await prepare(h, requiring: forEveryone)
        // Saved after the commit's own read: the node answers 412.
        await h.stub.moveBaseBeforeNextV2Put(
            seq: 1, envelope: try await CatalogFixtures.envelope([], attribute: CatalogFixtures.purchaseFQN))

        await expect(.storedAudienceMismatch(.purchase)) { try await commit(h, prepared) }

        XCTAssertEqual(h.fake.prompts.count, 1, "no second prompt")
        assertEqual(await v2Puts(h).count, 1, "only the one the node refused")
        assertEqual(try await h.service.storedAudience().kind, .purchase, "the other device's catalog stays")
    }

    func testAnUpdateTheNodeRefusedIsPreparedAgainUnderIt() async throws {
        let h = harness()
        let prepared = try await prepare(h, requiring: forEveryone)
        await h.stub.failV2Puts(status: 403, error: "passkey credential unknown", times: 1)
        await expect(.passkeyRefused) { try await commit(h, prepared) }
        XCTAssertTrue(prepared.isSpent)
        try await store(.campaign, seq: 1, on: h.stub)

        await expect(.storedAudienceMismatch(.campaign)) { try await commit(h, prepared) }

        XCTAssertEqual(h.fake.prompts.count, 1)
        assertEqual(await v2Puts(h).count, 1)
    }

    // MARK: - A whole publish for everyone

    private func publisher(_ stored: Kind) async throws -> PublisherHarness {
        let h = PublisherHarness(for: self, archiveManifest: .success(officialManifest), everyone: { _ in true })
        await h.stub.setBlobSizes([PublisherHarness.size])
        try await store(stored, on: h.stub)
        return h
    }

    func testAPublishForEveryoneNeverResealsACatalogForOthers() async throws {
        for stored in Kind.allCases {
            let h = try await publisher(stored)
            let outcome = await h.publish(requiredStoredAudience: forEveryone)
            if forEveryone.contains(stored) {
                XCTAssertNotNil(outcome.entry, "\(stored): \(outcome)")
                continue
            }
            XCTAssertEqual(outcome.beforeCommit, .storedAudienceMismatch(stored), "\(outcome)")
            XCTAssertEqual(h.passkey.prompts.count, 0, "\(stored)")
            XCTAssertEqual(h.approval.calls.count, 0, "\(stored)")
            assertEqual(await h.pushes(), 0, "\(stored)")
            assertEqual(await h.puts().count, 0, "\(stored)")
        }
    }

    func testACatalogSavedDuringTheUploadEndsThePublishAndItsRetries() async throws {
        let h = try await publisher(.noCatalog)
        let campaign = try await CatalogFixtures.envelope([], attribute: CatalogFixtures.campaignFQN)
        let stub = h.stub
        h.wire.before { request in
            guard request.url?.path.hasPrefix("/blobs/") == true else { return }
            await stub.setPointer(seq: 1, envelope: campaign)
        }

        let outcome = await h.publish(requiredStoredAudience: forEveryone)
        let failed = try XCTUnwrap(outcome.atCommit, "\(outcome)")

        XCTAssertEqual(failed.error, .storedAudienceMismatch(.campaign))
        let kept = try XCTUnwrap(failed.prepared)
        let retries: [(String, () async throws -> PublishedEntry)] = [
            ("the kept update", { try await h.publisher.commit(kept) }),
            ("the publication", {
                try await h.publisher.list(failed.publication, for: h.sub, requiredStoredAudience: self.forEveryone,
                                          requiredNewAudience: nil)
            }),
            ("the kept value", {
                try await h.publisher.list(failed.unlisted, requiredStoredAudience: self.forEveryone,
                                          requiredNewAudience: nil)
            }),
        ]
        for (reason, retry) in retries {
            do {
                _ = try await retry()
                XCTFail("\(reason): listed")
            } catch {
                XCTAssertEqual((error as? CatalogCommitFailure)?.error, .storedAudienceMismatch(.campaign), reason)
            }
        }
        do {
            _ = try await h.uploadAgain(failed.publication, prepared: nil, requiredStoredAudience: forEveryone)
            XCTFail("uploaded again")
        } catch {
            XCTAssertEqual(error as? IrohPublishError, .storedAudienceMismatch(.campaign))
        }
        XCTAssertEqual(h.passkey.prompts.count, 1)
        assertEqual(await h.puts().count, 0)
        assertEqual(await h.pushes(), 1)
    }
}

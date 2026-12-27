import ArkavoCatalog
import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import ArkavoPublishing

/// When a stored catalog is shown, or merged onto: it is verified for the account, and it is no older than the newest one
/// this device knows of. What that costs in requests, what never stops a creator, and the way on from each refusal.
final class StoredCatalogTests: CatalogTagServiceTestCase {
    /// Every way the service uses a stored catalog, one after the other.
    private func uses(_ h: Harness) -> [(name: String, run: () async throws -> Void)] {
        [
            ("a listing", { try await self.upsert(h, self.publication("rec-new")) }),
            ("a removal", { try await self.remove(h, "rec-a") }),
            ("the live catalog", { _ = try await h.service.readLiveCatalog() }),
            ("the stored audience", { _ = try await h.service.storedAudience() }),
        ]
    }

    /// The refusal `body` ends with, which has to be of `kind`.
    @discardableResult
    private func refusal(_ kind: StoredCatalogRefusal.Kind, _ context: String = "", file: StaticString = #filePath,
                         line: UInt = #line, _ body: () async throws -> Void) async throws -> StoredCatalogRefusal {
        var refused: StoredCatalogRefusal?
        do {
            try await body()
        } catch CatalogTagError.storedCatalogRefused(let refusal) {
            refused = refusal
        }
        XCTAssertEqual(refused?.kind, kind, context, file: file, line: line)
        return try XCTUnwrap(refused, context, file: file, line: line)
    }

    /// The service refuses every use, all for the same reason, and nothing was opened, sealed, prompted or sent.
    private func assertRefused(_ h: Harness, _ kind: StoredCatalogRefusal.Kind, _ context: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        var refusals = Set<StoredCatalogRefusal>()
        for use in uses(h) {
            refusals.insert(try await refusal(kind, "\(context): \(use.name)", file: file, line: line, use.run))
        }
        XCTAssertEqual(refusals.count, 1, context, file: file, line: line)
        await assertNothingDone(h, context, file: file, line: line)
    }

    private func assertNothingDone(_ h: Harness, _ context: String, file: StaticString = #filePath,
                                   line: UInt = #line) async {
        XCTAssertTrue(h.sealer.opens.isEmpty, context, file: file, line: line)
        XCTAssertTrue(h.sealer.seals.isEmpty, context, file: file, line: line)
        await assertNothingSigned(h, context, file: file, line: line)
    }

    private func pointer(seq: UInt64, owner: String? = nil, envelope: Data) throws -> CatalogPointer {
        try CatalogPointer(owner: owner ?? sub, seq: seq, catalogHash: CatalogStub.hash(envelope),
                           catalogSize: envelope.count, indexHash: Self.indexHash, issuedAt: Self.now)
    }

    // MARK: - Verified

    /// Another device's catalog is verified once; from then on, and after this device's own save, nothing is asked.
    func testAStoredCatalogIsVerifiedOnceAndThenKnown() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        let live = try await h.service.readLiveCatalog()
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-a"])
        XCTAssertEqual(h.identityKeys.asked, 1)

        _ = try await h.service.storedAudience()
        try await upsert(h, publication("rec-b"))
        _ = try await h.service.readLiveCatalog()
        try await remove(h, "rec-b")
        XCTAssertEqual(h.identityKeys.asked, 1, "the same catalog, and those this device saved")

        // The next launch, with the identity service out of reach.
        let later = harness(storage: h.storage, stub: h.stub)
        later.identityKeys.set(.unavailable)
        let again = try await later.service.readLiveCatalog()
        XCTAssertEqual(again.entries.map(\.contentID), ["rec-a"])
        XCTAssertEqual(later.identityKeys.asked, 0)

        // Another device saves: verified once more.
        try await seed(h, seq: 9, listing: ["rec-a", "rec-c"])
        _ = try await h.service.readLiveCatalog()
        _ = try await h.service.readLiveCatalog()
        XCTAssertEqual(h.identityKeys.asked, 2)
    }

    func testAnUnverifiableCatalogIsNeitherShownNorMergedOnto() async throws {
        let envelope = try await CatalogFixtures.envelope(listing: ["rec-a"])
        let signed = try pointer(seq: 4, envelope: envelope)
        let good = CatalogSigningFixtures.bundle(pointer: signed.bytes)
        let other = CatalogSigningFixtures.bundle(pointer: try pointer(seq: 3, envelope: envelope).bytes)
        func bundle(attestation: Data? = nil, signature: Data? = nil) throws -> Data {
            try CatalogBundle(pointer: good.pointer, credentialID: good.credentialID, authenticatorData: good.authenticatorData,
                              clientDataJSON: good.clientDataJSON, signature: signature ?? good.signature,
                              attestation: attestation ?? good.attestation).encoded()
        }
        let cases: [(String, Data, CatalogSigningFixtures.IdentityKeys.Behavior)] = [
            ("another pointer's signature", try bundle(signature: other.signature), .listed),
            ("another account's passkey",
             try bundle(attestation: CatalogSigningFixtures.attestation(for: TestTokens.owner)), .listed),
            ("an attestation that is none", try bundle(attestation: Data(repeating: 7, count: 300)), .listed),
            ("a key the identity service doesn't list", try bundle(), .notListed),
        ]
        for (context, body, keys) in cases {
            let h = harness()
            await h.stub.storeDocument(envelope, hash: CatalogStub.hash(envelope))
            await h.stub.setV2Response(status: 200, body: body)
            h.identityKeys.set(keys)
            try await assertRefused(h, .unverified, context)
            XCTAssertEqual(h.seqs.known(sub: sub), KnownCatalog(), context)
        }
    }

    /// Without the key set nobody knows whether the catalog verifies: nothing is changed, and a retry succeeds.
    func testWithoutTheIdentityServicesKeysNothingIsChangedAndARetryWorks() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        h.identityKeys.set(.unavailable)
        for use in uses(h) { await expect(.identityUnavailable, use.name, use.run) }
        await assertNothingDone(h, "no key set")
        XCTAssertEqual(h.seqs.known(sub: sub), KnownCatalog())

        h.identityKeys.set(.listed)
        try await upsert(h, publication("rec-b"))
        let listed = try await h.stub.currentCatalog()?.entries.map(\.contentID)
        XCTAssertEqual(listed, ["rec-a", "rec-b"])
    }

    /// The commit's own read of a catalog another device saved during an upload. The prepared update stays usable.
    func testAKeySetOutOfReachAtTheCommitKeepsThePreparedUpdate() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication("rec-b")))
        try await seed(h, seq: 4, listing: ["rec-a", "rec-c"])
        h.identityKeys.set(.unavailable)
        await expect(.identityUnavailable) { try await commit(h, prepared) }
        XCTAssertFalse(prepared.isSpent)
        let puts = await nodePuts(h)
        XCTAssertEqual(puts, 0)

        h.identityKeys.set(.listed)
        try await commit(h, prepared)
        let listed = try await h.stub.currentCatalog()?.entries.map(\.contentID)
        XCTAssertEqual(listed, ["rec-a", "rec-b", "rec-c"])
    }

    /// An attestation dated after this device's clock says that the clock is wrong, not the catalog.
    func testASlowClockRefusesNoCatalog() async throws {
        let before = Date(timeIntervalSince1970: 1_000_000_000)
        let h = harness(clock: { before })
        try await seed(h, seq: 3, listing: ["rec-a"])
        let live = try await h.service.readLiveCatalog()
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-a"])
    }

    // MARK: - Never older

    func testAnOlderCatalogIsNeitherShownNorMergedOnto() async throws {
        for (context, known) in [("read", false), ("saved", true)] {
            let h = harness()
            try await seed(h, seq: 5, listing: ["rec-a"])
            if known { try await upsert(h, publication("rec-b")) } else { _ = try await h.service.readLiveCatalog() }
            let newest: UInt64 = known ? 6 : 5
            XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, newest, context)

            for seq in [newest - 1, newest] {
                let later = harness(storage: h.storage)
                try await seed(later, seq: seq, listing: ["rec-a", "rec-other"])
                try await assertRefused(later, .outdated, "\(context), \(seq) after \(newest)")
                XCTAssertEqual(later.seqs.known(sub: sub).newest?.seq, newest, context)

                // Whether it is the account's too is said with it, so without the key set nothing is.
                later.identityKeys.set(.unavailable)
                for use in uses(later) { await expect(.identityUnavailable, "\(context): \(use.name)", use.run) }
                XCTAssertEqual(later.seqs.known(sub: sub).newest?.seq, newest, context)
            }
        }
    }

    func testNoCatalogWhereOneWasKnownStartsNoOther() async throws {
        let h = harness()
        try await upsert(h, publication("rec-a"))
        // The same device, and a node with nothing.
        let later = harness(storage: h.storage)
        try await assertRefused(later, .missing, "gone")
        XCTAssertEqual(later.seqs.known(sub: sub).newest?.seq, 1)
    }

    /// The catalog goes back while the prompt is up, or during an upload: the update isn't saved over it.
    func testACatalogThatGoesBackBeforeTheSaveEndsIt() async throws {
        let h = harness()
        try await seed(h, seq: 5, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication("rec-b")))
        try await seed(h, seq: 4, listing: [])
        try await refusal(.outdated) { try await commit(h, prepared) }
        await h.stub.setV2Response(status: 404, body: Data(#"{"error":"catalog not found"}"#.utf8))
        try await refusal(.missing) { try await commit(h, prepared) }
        XCTAssertFalse(prepared.isSpent)
        let puts = await nodePuts(h)
        XCTAssertEqual(puts, 0)

        // The kept update can still be saved, over the older one once the creator goes on from that.
        await h.stub.clearV2Response()
        let refused = try await refusal(.outdated) { try await commit(h, prepared) }
        try await accept(h, refused, outdated: true)
        try await commit(h, prepared)
        let listed = try await h.stub.currentCatalog()?.entries.map(\.contentID)
        XCTAssertEqual(listed, ["rec-b"])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 7, "above the newest known and the prepared one")
    }

    // MARK: - What never stops a creator

    /// A signature whose save never landed, or whose answer was lost, confirms nothing.
    func testASignedSeqThatWasNeverSavedStopsNothing() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        await h.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        await expect(.httpFailure(503, "storage unavailable")) { try await upsert(h, publication("rec-b")) }
        XCTAssertEqual(h.seqs.highest(sub: sub), 4)
        XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 3)
        _ = try await h.service.readLiveCatalog()

        await h.stub.loseNextV2PutResponse()
        await expect(.outcomeUnknown) { try await upsert(h, publication("rec-b")) }
        XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 3, "nobody knows yet")
        let live = try await h.service.readLiveCatalog()
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-a", "rec-b"])
        XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 5, "it was saved after all")

        // On a new node account, one signed for a first catalog that was never saved.
        let first = harness()
        await first.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        await expect(.httpFailure(503, "storage unavailable")) { try await upsert(first, publication("rec-a")) }
        try await upsert(first, publication("rec-a"))
        XCTAssertEqual(first.seqs.known(sub: sub).newest?.seq, 2)
    }

    /// Two devices of one account save in turn, each over the other's.
    func testTwoDevicesTakeTurns() async throws {
        let one = harness()
        let two = harness(stub: one.stub)
        for turn in 0..<3 {
            try await upsert(one, publication("one-\(turn)"))
            try await upsert(two, publication("two-\(turn)"))
        }
        let listed = try await one.stub.currentCatalog()?.entries.count
        XCTAssertEqual(listed, 6)
        XCTAssertEqual(one.seqs.known(sub: sub).newest?.seq, 5)
        XCTAssertEqual(two.seqs.known(sub: sub).newest?.seq, 6)
    }

    /// A read that was on its way while this device saved comes back with the catalog from before: no refusal, and what
    /// is known stays the newer one.
    func testAReadThatASaveOvertakesIsNotRefused() async throws {
        let h = harness()
        let envelope = try await seed(h, seq: 3, listing: ["rec-a"])
        let old = CatalogSigningFixtures.bundle(pointer: try pointer(seq: 3, envelope: envelope).bytes).encoded()
        let stub = h.stub
        let saved = Mutex<(@Sendable () async throws -> Void)?>(nil)
        let service = CatalogTagService.test(
            stub: stub, transport: PublishingTransport { request in
                let save = saved.withLock { save in
                    defer { save = nil }
                    return save
                }
                guard let save else { return try await stub.transport(request) }
                try await save()
                return (old, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            storage: h.storage, tokenProvider: { [token = Self.validToken] in token }, manifests: h.manifests,
            now: { Self.now })
        let publication = publication("rec-b")
        saved.withLock { $0 = { _ = try await h.service.upsert(publication) } }
        let live = try await service.readLiveCatalog()
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-a"])
        XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 4)
    }

    // MARK: - Emptied

    /// After this device emptied its catalog a node with none has lost nothing, and an older one is still older: also once
    /// the node had none.
    func testAnEmptiedCatalogMayBeGoneAndAnOlderOneStaysOlder() async throws {
        let h = harness()
        try await seed(h, seq: 5, listing: ["rec-a"])
        let emptied = try await h.service.removeAll()
        XCTAssertTrue(emptied)
        let newest = try XCTUnwrap(h.seqs.known(sub: sub).newest)
        XCTAssertEqual(newest.seq, 6)
        XCTAssertTrue(newest.isEmpty)
        _ = try await h.service.readLiveCatalog()
        XCTAssertEqual(h.seqs.known(sub: sub).newest, newest, "reading it again says nothing new")

        let older = harness(storage: h.storage)
        try await seed(older, seq: 5, listing: ["rec-a"])
        try await assertRefused(older, .outdated, "before the node had none")

        // The node has none, for every use; then the older one again.
        let gone = harness(storage: h.storage)
        for _ in 0..<2 {
            let live = try await gone.service.readLiveCatalog()
            XCTAssertNil(live.envelopeHash)
            let audience = try await gone.service.storedAudience()
            XCTAssertEqual(audience, .noCatalog)
        }
        try await remove(gone, "rec-a")
        XCTAssertEqual(gone.seqs.known(sub: sub), KnownCatalog(newest: newest), "nothing is forgotten")
        try await seed(gone, seq: 5, listing: ["rec-a"])
        try await assertRefused(gone, .outdated, "after the node had none")
    }

    /// The same on a device that only read the emptied catalog, whichever way it was emptied: once it opened it, it knows
    /// that a node without one has lost nothing.
    func testADeviceThatReadAnEmptiedCatalogMissesNothing() async throws {
        for emptiesWhole in [false, true] {
            let context = "emptied as a whole: \(emptiesWhole)"
            let h = harness()
            try await upsert(h, publication("rec-a"))
            if emptiesWhole { _ = try await h.service.removeAll() } else { try await remove(h, "rec-a") }

            let reader = harness(stub: h.stub)
            _ = try await reader.service.storedAudience()
            XCTAssertEqual(reader.seqs.known(sub: sub).newest?.isEmpty, false, "\(context): not opened yet")
            let live = try await reader.service.readLiveCatalog()
            XCTAssertEqual(live.entries, [], context)
            XCTAssertEqual(reader.seqs.known(sub: sub).newest?.isEmpty, true, context)

            let gone = harness(storage: reader.storage)
            let none = try await gone.service.readLiveCatalog()
            XCTAssertNil(none.envelopeHash, context)
            try await upsert(gone, publication("rec-b"))
            let stored = await gone.stub.v2Pointer?.seq
            XCTAssertEqual(stored, 3, context)
        }
        // One that lists nothing and says who the creator is isn't empty.
        let h = harness()
        var catalog = ArkavoCatalog.CreatorCatalog(owner: sub)
        try catalog.setProfile(AccountProfile(description: "Films about bridges."))
        let envelope = try await CatalogFixtures.envelope(document: catalog.encoded(), attribute: CatalogFixtures.campaignFQN)
        await h.stub.setPointer(seq: 3, envelope: envelope)
        _ = try await h.service.readLiveCatalog()
        let gone = harness(storage: h.storage)
        try await assertRefused(gone, .missing, "a profile")
    }

    /// The first publish after an emptied catalog, with the empty one still there or gone.
    func testAPublishAfterEmptyingStartsAfresh() async throws {
        for isGone in [false, true] {
            let context = isGone ? "gone" : "still there"
            let h = harness()
            try await seed(h, seq: 5, listing: ["rec-a"])
            let emptied = try await h.service.removeAll()
            XCTAssertTrue(emptied, context)
            let later = harness(storage: h.storage, stub: isGone ? nil : h.stub)
            _ = try await later.service.readLiveCatalog()
            try await upsert(later, publication("rec-b"))
            let listed = try await later.stub.currentCatalog()?.entries.map(\.contentID)
            XCTAssertEqual(listed, ["rec-b"], context)
            XCTAssertEqual(later.seqs.known(sub: sub).newest?.seq, 7, "\(context): above every seq this device used")
            XCTAssertEqual(later.seqs.known(sub: sub).newest?.isEmpty, false, context)
            try await upsert(later, publication("rec-c"))
            let both = try await later.stub.currentCatalog()?.entries.map(\.contentID)
            XCTAssertEqual(both, ["rec-b", "rec-c"], context)
        }
    }

    /// Emptying keeps nothing of what is stored, so an account can always be deleted: whatever the node has, and with
    /// the identity service's keys out of reach. The empty catalog is newer than all this device knows of.
    func testEmptyingIsHeldToNoneOfIt() async throws {
        let h = harness()
        try await seed(h, seq: 8, listing: ["rec-a"])
        _ = try await h.service.readLiveCatalog()
        let later = harness(storage: h.storage)
        try await seed(later, seq: 5, listing: ["rec-a"])
        later.identityKeys.set(.unavailable)
        let exists = try await later.service.hasCatalog()
        XCTAssertTrue(exists)
        let emptied = try await later.service.removeAll()
        XCTAssertTrue(emptied)
        let stored = await later.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 9)
        XCTAssertEqual(later.identityKeys.asked, 0)

        let gone = harness(storage: h.storage)
        let none = try await gone.service.hasCatalog()
        XCTAssertFalse(none)

        h.seqs.forgetConfirmed(sub: sub)
        let live = try await gone.service.readLiveCatalog()
        XCTAssertNil(live.envelopeHash, "after the account was deleted anyway")
    }

    // MARK: - The creator's word

    private func accept(_ h: Harness, _ refusal: StoredCatalogRefusal, unverified: Bool = false,
                        outdated: Bool = false) async throws {
        try await h.service.acceptStoredCatalog(refusal, unverified: unverified, outdated: outdated)
    }

    func testTheCreatorCanGoOnFromAnOlderCatalog() async throws {
        let h = harness()
        try await seed(h, seq: 8, listing: ["rec-a", "rec-b"])
        _ = try await h.service.readLiveCatalog()
        try await seed(h, seq: 5, listing: ["rec-a"])
        let refused = try await refusal(.outdated) { try await upsert(h, publication("rec-c")) }

        XCTAssertFalse(refused.isNewestKnownEmpty)

        try await accept(h, refused, outdated: true)
        await assertNothingSigned(h, "accepting")
        XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 5, "the newest one from now on")
        XCTAssertNil(h.seqs.known(sub: sub).accepted)
        let asked = h.identityKeys.asked
        let live = try await h.service.readLiveCatalog()
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-a"])
        XCTAssertFalse(live.isUnverified)
        XCTAssertEqual(h.identityKeys.asked, asked, "it verified when it was accepted")
        // Still no older one.
        let older = harness(storage: h.storage)
        try await seed(older, seq: 4, listing: ["rec-a", "rec-x"])
        try await assertRefused(older, .outdated, "older than the accepted one")

        try await upsert(h, publication("rec-c"))
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 9, "newer than any this device knew of")
    }

    /// One device emptied the catalog and the account started again on another, at a lower seq: the creator is asked once,
    /// and hears that nothing is lost. Every save after that is newer.
    func testAnAcceptedOlderCatalogIsTheOneNewerOnesAreComparedWith() async throws {
        let h = harness()
        try await seed(h, seq: 5, listing: ["rec-a"])
        _ = try await h.service.removeAll()
        XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 6)
        let elsewhere = harness()
        let here = harness(storage: h.storage, stub: elsewhere.stub)
        try await upsert(elsewhere, publication("rec-0"))
        let refused = try await refusal(.outdated) { _ = try await here.service.readLiveCatalog() }
        XCTAssertTrue(refused.isNewestKnownEmpty, "nothing that was listed since is lost")
        try await accept(here, refused, outdated: true)
        for save in 1...7 {
            try await upsert(elsewhere, publication("rec-\(save)"))
            let live = try await here.service.readLiveCatalog()
            XCTAssertEqual(live.entries.count, save + 1, "save \(save)")
            XCTAssertEqual(here.seqs.known(sub: sub).newest?.seq, UInt64(save + 1))
        }
        try await upsert(here, publication("rec-here"))
        let stored = await here.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 9)
    }

    /// The newest catalog is back where the creator had accepted an older one, or none: it is used, and the acceptance is
    /// over.
    func testTheNewestCatalogIsUsedWhenItIsBack() async throws {
        for acceptsAbsence in [false, true] {
            let h = harness()
            let newest = try await seed(h, seq: 8, listing: ["rec-a", "rec-b"])
            _ = try await h.service.readLiveCatalog()
            let later = harness(storage: h.storage)
            if !acceptsAbsence { try await seed(later, seq: 5, listing: ["rec-a"]) }
            let kind: StoredCatalogRefusal.Kind = acceptsAbsence ? .missing : .outdated
            let refused = try await refusal(kind) { _ = try await later.service.readLiveCatalog() }
            try await accept(later, refused, outdated: !acceptsAbsence)
            _ = try await later.service.readLiveCatalog()

            await later.stub.setPointer(seq: 8, envelope: newest)
            let live = try await later.service.readLiveCatalog()
            XCTAssertEqual(live.entries.map(\.contentID), ["rec-a", "rec-b"], "\(kind)")
            XCTAssertNil(later.seqs.known(sub: sub).accepted, "\(kind)")
            try await seed(later, seq: 5, listing: ["rec-a"])
            try await refusal(.outdated, "\(kind)") { _ = try await later.service.readLiveCatalog() }
        }
    }

    func testTheCreatorCanGoOnWithoutTheCatalogThatIsGone() async throws {
        let h = harness()
        try await seed(h, seq: 8, listing: ["rec-a"])
        _ = try await h.service.readLiveCatalog()
        let later = harness(storage: h.storage)
        let refused = try await refusal(.missing) { try await upsert(later, publication("rec-b")) }
        try await accept(later, refused)
        let live = try await later.service.readLiveCatalog()
        XCTAssertNil(live.envelopeHash)
        XCTAssertEqual(later.seqs.known(sub: sub).newest?.seq, 8, "still the newest known")

        // Going on without one says nothing for an older one.
        let older = harness(storage: h.storage)
        try await seed(older, seq: 7, listing: ["rec-a"])
        try await assertRefused(older, .outdated, "older")

        try await upsert(later, publication("rec-b"))
        let stored = await later.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 9)
    }

    /// The identity service doesn't list the key a catalog was attested with.
    func testTheCreatorCanGoOnFromACatalogThatCannotBeVerified() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        h.identityKeys.set(.notListed)
        let refused = try await refusal(.unverified) { try await upsert(h, publication("rec-b")) }
        h.identityKeys.set(.unavailable)
        await expect(.identityUnavailable, "nobody can say that it still can't be verified") {
            try await accept(h, refused, unverified: true)
        }
        XCTAssertEqual(h.seqs.known(sub: sub), KnownCatalog())

        h.identityKeys.set(.notListed)
        try await accept(h, refused, unverified: true)
        XCTAssertNil(h.seqs.known(sub: sub).newest, "accepting it doesn't verify it")
        // Any other is held to the rules, and the seq of this one, which anybody can make up, is no part of them.
        for seq in [2, 3, 4] as [UInt64] {
            let other = harness(storage: h.storage)
            other.identityKeys.set(.notListed)
            try await seed(other, seq: seq, listing: ["rec-x"])
            try await assertRefused(other, .unverified, "another at \(seq)")
        }
        let gone = harness(storage: h.storage)
        try await assertRefused(gone, .missing, "the accepted one is gone")

        try await upsert(h, publication("rec-b"))
        let listed = try await h.stub.currentCatalog()?.entries.map(\.contentID)
        XCTAssertEqual(listed, ["rec-a", "rec-b"])
        XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 4)

        // Another account's pointer is none of the creator's, whatever they say.
        let foreign = harness()
        let envelope = try await CatalogFixtures.envelope(listing: ["rec-a"], owner: TestTokens.owner)
        await foreign.stub.setV2Response(status: 200, body: CatalogSigningFixtures.bundle(
            pointer: try pointer(seq: 3, owner: TestTokens.owner, envelope: envelope).bytes).encoded())
        await expect(.catalogUnreadable) { try await accept(foreign, refused, unverified: true) }
    }

    /// A catalog that couldn't be verified has any seq. Going on from it never refuses the creator's own next one.
    func testTheSeqOfAnAcceptedUnverifiedCatalogRefusesNoOther() async throws {
        for (context, known) in [("one is confirmed", true), ("none is", false)] {
            let h = harness()
            if known {
                try await seed(h, seq: 8, listing: ["rec-a", "rec-b"])
                _ = try await h.service.readLiveCatalog()
            }
            let forged = harness(storage: h.storage)
            forged.identityKeys.set(.notListed)
            try await seed(forged, seq: 100_000, listing: [])
            let refused = try await refusal(.unverified, context) { _ = try await forged.service.readLiveCatalog() }
            try await accept(forged, refused, unverified: true)
            _ = try await forged.service.readLiveCatalog()
            XCTAssertEqual(h.seqs.known(sub: sub).floor, known ? 8 : nil, context)

            try await seed(h, seq: 9, listing: ["rec-a", "rec-b", "rec-c"])
            let live = try await h.service.readLiveCatalog()
            XCTAssertEqual(live.entries.count, 3, context)
            XCTAssertEqual(h.seqs.known(sub: sub), KnownCatalog(newest: h.seqs.known(sub: sub).newest), "\(context): over")
            XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 9, context)
        }
    }

    /// The live catalog says so while it can't be verified, and is one like any other from the read on where it can.
    func testAnAcceptedCatalogIsVerifiedAsSoonAsItCanBe() async throws {
        for (context, newest) in [("newer than any known", 3), ("older than one", 8)] as [(String, UInt64)] {
            let h = harness()
            try await seed(h, seq: newest, listing: ["rec-old"])
            _ = try await h.service.readLiveCatalog()
            try await seed(h, seq: 5, listing: ["rec-a"])
            h.identityKeys.set(.notListed)
            let kind: StoredCatalogRefusal.Kind = newest > 5 ? .unverifiedAndOutdated : .unverified
            let refused = try await refusal(kind, context) { _ = try await h.service.readLiveCatalog() }
            try await accept(h, refused, unverified: true, outdated: kind.isOutdated)
            for keys in [.notListed, .unavailable] as [CatalogSigningFixtures.IdentityKeys.Behavior] {
                h.identityKeys.set(keys)
                let live = try await h.service.readLiveCatalog()
                XCTAssertEqual(live.entries.map(\.contentID), ["rec-a"], context)
                XCTAssertTrue(live.isUnverified, "\(context), \(keys)")
                XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, newest, context)
            }

            h.identityKeys.set(.listed)
            let live = try await h.service.readLiveCatalog()
            XCTAssertFalse(live.isUnverified, context)
            XCTAssertEqual(h.seqs.known(sub: sub), KnownCatalog(newest: h.seqs.known(sub: sub).newest), context)
            XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, 5, context)
            h.identityKeys.set(.unavailable)
            let again = try await h.service.readLiveCatalog()
            XCTAssertEqual(again, live, "\(context): known now")
            try await upsert(h, publication("rec-b"))
            let stored = await h.stub.v2Pointer?.seq
            XCTAssertEqual(stored, max(newest, 5) + 1, context)
        }
    }

    // MARK: - How far a seq is followed

    private var reach: UInt64 { CatalogSeqStore.unverifiedReach }
    private let outOfReach = CatalogTagError.storedCatalogOutOfReach(.unverified)

    /// A catalog that can't be verified, with a seq further up than an update here goes.
    func testASeqBeyondTheReachIsNotFollowed() async throws {
        for (context, known) in [("one is confirmed", true), ("none is", false)] {
            for seq in [CatalogPointer.maxSeq - 1, CatalogPointer.maxSeq, (known ? 8 : 0) + reach + 1] {
                let context = "\(context), \(seq)"
                let honest = harness()
                try await seed(honest, seq: 8, listing: ["rec-a"])
                if known { _ = try await honest.service.readLiveCatalog() }

                let h = harness(storage: honest.storage)
                try await seed(h, seq: seq, listing: ["rec-a"])
                h.identityKeys.set(.notListed)
                // Never the error of a catalog that can't be read for the moment: no retry gets further.
                for use in uses(h) { await expect(outOfReach, "\(context): \(use.name)", use.run) }
                await expect(outOfReach, "\(context): emptying") { _ = try await h.service.removeAll() }
                h.identityKeys.set(.unavailable)
                await expect(.identityUnavailable, "\(context): emptying") { _ = try await h.service.removeAll() }
                await assertNothingSigned(h, context)
                XCTAssertNil(h.seqs.highest(sub: sub), context)
                XCTAssertEqual(h.seqs.known(sub: sub).newest?.seq, known ? 8 : nil, context)
                // What another version accepted is held to it all the same.
                let pointer = await h.stub.v2Pointer
                let id = StoredPointerID(try XCTUnwrap(pointer))
                XCTAssertTrue(h.seqs.accept(.pointer(id), over: h.seqs.known(sub: sub), sub: sub))
                await expect(outOfReach, "\(context): accepted") { try await upsert(h, publication("rec-b")) }
                await assertNothingSigned(h, context)

                // The node as it should be, again.
                try await upsert(honest, publication("rec-b"))
                let next = await honest.stub.v2Pointer?.seq
                XCTAssertEqual(next, 9, context)
                let emptied = try await honest.service.removeAll()
                XCTAssertTrue(emptied, context)
            }
        }
    }

    /// Until the catalog verifies, or another device saves one: then this device goes on by itself.
    func testACatalogOutOfReachIsUsedOnceItVerifies() async throws {
        let h = harness()
        try await seed(h, seq: 1_000 + reach, listing: ["rec-a"])
        h.identityKeys.set(.notListed)
        for use in uses(h) { await expect(outOfReach, use.name, use.run) }
        h.identityKeys.set(.unavailable)
        for use in uses(h) { await expect(.identityUnavailable, use.name, use.run) }
        h.identityKeys.set(.listed)
        try await upsert(h, publication("rec-b"))
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 1_001 + reach)
    }

    /// An account that is deleted next: the creator's signature empties its catalog whatever the seq, and whoever signed it.
    func testTheCatalogOfAnAccountThatEndsIsEmptiedWhateverItsSeq() async throws {
        for keys in [CatalogSigningFixtures.IdentityKeys.Behavior.notListed, .unavailable] {
            for seq in [reach + 1, CatalogPointer.maxSeq - 1] {
                let h = harness()
                try await seed(h, seq: seq, listing: ["rec-a"])
                h.identityKeys.set(keys)
                let emptied = try await h.service.removeAll(for: sub, endsAccount: true, phase: { _ in })
                XCTAssertTrue(emptied, "\(seq)")
                let stored = await h.stub.v2Pointer?.seq
                XCTAssertEqual(stored, seq + 1)
                let left = try await h.stub.currentCatalog()?.entries.count
                XCTAssertEqual(left, 0)
                XCTAssertEqual(h.fake.prompts.count, 1, "the creator signed for it")
            }

            // Another device saves before the update arrives: the next signature follows that one too.
            let moved = harness()
            try await seed(moved, seq: 3, listing: ["rec-a"])
            await moved.stub.moveBaseBeforeNextV2Put(seq: reach * 9, envelope: try await CatalogFixtures.envelope(listing: ["rec-b"]))
            moved.identityKeys.set(keys)
            let emptied = try await moved.service.removeAll(for: sub, endsAccount: true, phase: { _ in })
            XCTAssertTrue(emptied)
            let stored = await moved.stub.v2Pointer?.seq
            XCTAssertEqual(stored, reach * 9 + 1)

            // No number is above the last one.
            let last = harness()
            try await seed(last, seq: CatalogPointer.maxSeq, listing: ["rec-a"])
            last.identityKeys.set(keys)
            await expect(keys == .notListed ? outOfReach : .identityUnavailable) {
                _ = try await last.service.removeAll(for: sub, endsAccount: true, phase: { _ in })
            }
            await assertNothingSigned(last, "the last seq")
        }
    }

    /// The highest seq that is followed, again and again: each takes a prompt and one step.
    func testEachPromptTakesAtMostOneStep() async throws {
        let storage = MemoryStorage()
        var highest: UInt64 = 0
        for step in 1...6 {
            let h = harness(storage: storage)
            h.identityKeys.set(.notListed)
            try await seed(h, seq: highest + reach, listing: ["rec-a"])
            if step.isMultiple(of: 2) {
                let refused = try await refusal(.unverified) { _ = try await h.service.readLiveCatalog() }
                try await accept(h, refused, unverified: true)
                try await upsert(h, publication("rec-b"))
            } else {
                _ = try await h.service.removeAll()
            }
            highest += reach + 1
            XCTAssertEqual(h.seqs.highest(sub: sub), highest, "\(step)")
            XCTAssertEqual(h.fake.prompts.count, 1, "\(step)")
        }
        XCTAssertGreaterThan((CatalogPointer.maxSeq - highest) / (reach + 1), 8_000_000_000)

        // The creator's own catalog, whose seq was never near.
        let honest = harness(storage: storage)
        try await seed(honest, seq: 9, listing: ["rec-a"])
        let refused = try await refusal(.outdated) { _ = try await honest.service.readLiveCatalog() }
        try await accept(honest, refused, outdated: true)
        try await upsert(honest, publication("rec-b"))
        let stored = await honest.stub.v2Pointer?.seq
        XCTAssertEqual(stored, highest + 1)
    }

    /// The account signed it, so its seq is the account's own, however high: a new device goes on from it.
    func testAVerifiedSeqIsFollowedWhateverItIs() async throws {
        for empties in [false, true] {
            let h = harness()
            try await seed(h, seq: reach * 1_000, listing: ["rec-a"])
            if empties {
                let emptied = try await h.service.removeAll()
                XCTAssertTrue(emptied)
            } else {
                try await upsert(h, publication("rec-b"))
            }
            let stored = await h.stub.v2Pointer?.seq
            XCTAssertEqual(stored, reach * 1_000 + 1, "\(empties)")
        }
    }

    /// Both facts are reported, and going on takes the creator's word about both.
    func testACatalogThatIsBothIsAcceptedOnlyAsBoth() async throws {
        let h = harness()
        try await seed(h, seq: 8, listing: ["rec-a", "rec-b"])
        _ = try await h.service.readLiveCatalog()
        try await seed(h, seq: 5, listing: ["rec-a"])
        h.identityKeys.set(.notListed)
        let refused = try await refusal(.unverifiedAndOutdated) { _ = try await h.service.readLiveCatalog() }
        let known = h.seqs.known(sub: sub)
        let reads = await h.stub.requests.count
        for (unverified, outdated) in [(false, false), (true, false), (false, true)] {
            await expect(.storedCatalogRefused(refused), "\(unverified), \(outdated)") {
                try await accept(h, refused, unverified: unverified, outdated: outdated)
            }
        }
        let after = await h.stub.requests.count
        XCTAssertEqual(after, reads, "nothing was asked")
        XCTAssertEqual(h.seqs.known(sub: sub), known)

        try await accept(h, refused, unverified: true, outdated: true)
        let live = try await h.service.readLiveCatalog()
        XCTAssertEqual(live.entries.map(\.contentID), ["rec-a"])
        try await upsert(h, publication("rec-c"))
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 9)
    }

    /// Each kind takes the creator's word about what it is, and about nothing else.
    func testWhatTheCreatorWasToldHasToBeWhatWasRefused() async throws {
        let h = harness()
        for kind in StoredCatalogRefusal.Kind.allCases {
            let refused = StoredCatalogRefusal(kind: kind, sub: sub, pointer: nil, known: KnownCatalog())
            for unverified in [false, true] {
                for outdated in [false, true] where unverified != kind.isUnverified || outdated != kind.isOutdated {
                    await expect(.storedCatalogRefused(refused), "\(kind), \(unverified), \(outdated)") {
                        try await accept(h, refused, unverified: unverified, outdated: outdated)
                    }
                }
            }
        }
        let requests = await h.stub.requests.count
        XCTAssertEqual(requests, 0)
    }

    /// The node has something else by the time the creator answers: the word was about what was refused.
    func testAcceptingIsForTheVeryCatalogThatWasRefused() async throws {
        // `make` gets the envelope of the newest catalog.
        typealias Change = (name: String, make: (Harness, Data) async throws -> Void)
        let changes: [Change] = [
            ("another older one", { h, _ in try await self.seed(h, seq: 4, listing: []) }),
            ("another at the same seq", { h, _ in try await self.seed(h, seq: 5, listing: ["rec-x"]) }),
            ("a newer one", { h, _ in try await self.seed(h, seq: 9, listing: ["rec-x"]) }),
            ("the newest known again", { h, newest in await h.stub.setPointer(seq: 8, envelope: newest) }),
            ("none", { h, _ in
                await h.stub.setV2Response(status: 404, body: Data(#"{"error":"catalog not found"}"#.utf8))
            }),
            ("the same one, which doesn't verify now", { h, _ in h.identityKeys.set(.notListed) }),
        ]
        for change in changes {
            let h = harness()
            let newest = try await seed(h, seq: 8, listing: ["rec-a", "rec-b"])
            _ = try await h.service.readLiveCatalog()
            try await seed(h, seq: 5, listing: ["rec-a"])
            let refused = try await refusal(.outdated, change.name) { _ = try await h.service.readLiveCatalog() }
            let known = h.seqs.known(sub: sub)
            try await change.make(h, newest)
            await expect(.storedCatalogChanged, change.name) { try await accept(h, refused, outdated: true) }
            XCTAssertEqual(h.seqs.known(sub: sub), known, change.name)
            await assertNothingSigned(h, change.name)
        }

        // The absence of one, and there is one now.
        let h = harness()
        try await seed(h, seq: 8, listing: ["rec-a"])
        _ = try await h.service.readLiveCatalog()
        await h.stub.setV2Response(status: 404, body: Data(#"{"error":"catalog not found"}"#.utf8))
        let missing = try await refusal(.missing) { _ = try await h.service.readLiveCatalog() }
        await h.stub.clearV2Response()
        try await seed(h, seq: 5, listing: ["rec-a"])
        await expect(.storedCatalogChanged) { try await accept(h, missing) }
        XCTAssertNil(h.seqs.known(sub: sub).accepted)
    }

    /// This device saved or read a newer one since: the creator was told about another one.
    func testAcceptingIsOverWhenThisDeviceKnowsMore() async throws {
        let h = harness()
        try await seed(h, seq: 8, listing: ["rec-a", "rec-b"])
        _ = try await h.service.readLiveCatalog()
        try await seed(h, seq: 5, listing: ["rec-a"])
        let refused = try await refusal(.outdated) { _ = try await h.service.readLiveCatalog() }
        let newer = ConfirmedCatalog(seq: 12, pointerDigest: Data(repeating: 1, count: 32), isEmpty: false)
        h.seqs.confirm(newer, sub: sub)
        await expect(.storedCatalogChanged) { try await accept(h, refused, outdated: true) }
        XCTAssertEqual(h.seqs.known(sub: sub), KnownCatalog(newest: newer))
        // Accepted once, it is no refusal any more.
        let again = try await refusal(.outdated) { _ = try await h.service.readLiveCatalog() }
        try await accept(h, again, outdated: true)
        await expect(.storedCatalogChanged) { try await accept(h, again, outdated: true) }
    }

    func testAcceptingIsForTheAccountThatWasRefused() async throws {
        let h = harness()
        try await seed(h, seq: 8, listing: ["rec-a", "rec-b"])
        _ = try await h.service.readLiveCatalog()
        try await seed(h, seq: 5, listing: ["rec-a"])
        let refused = try await refusal(.outdated) { _ = try await h.service.readLiveCatalog() }
        let known = h.seqs.known(sub: sub)
        let reads = await h.stub.requests.count
        h.credentials.sub = TestTokens.owner
        await expect(.notAuthenticated) { try await accept(h, refused, outdated: true) }
        h.credentials.token = nil
        await expect(.notAuthenticated) { try await accept(h, refused, outdated: true) }
        let after = await h.stub.requests.count
        XCTAssertEqual(after, reads, "nothing was asked")
        XCTAssertEqual(h.seqs.known(sub: sub), known)
        XCTAssertEqual(h.seqs.known(sub: TestTokens.owner), KnownCatalog())
    }

    /// An app can say from when the older catalog is, and says nothing that an unverified one claims.
    func testOnlyAVerifiedOlderCatalogHasADate() async throws {
        for (kind, keys) in [(.outdated, .listed), (.unverifiedAndOutdated, .notListed)]
            as [(StoredCatalogRefusal.Kind, CatalogSigningFixtures.IdentityKeys.Behavior)] {
            let h = harness()
            try await seed(h, seq: 8, listing: ["rec-a", "rec-b"])
            _ = try await h.service.readLiveCatalog()
            try await seed(h, seq: 5, listing: ["rec-a"])
            h.identityKeys.set(keys)
            let refused = try await refusal(kind) { _ = try await h.service.readLiveCatalog() }
            let stored = await h.stub.v2Pointer
            XCTAssertEqual(refused.issuedAt, kind == .outdated ? try XCTUnwrap(stored).issuedAt : nil, "\(kind)")
            // The date is part of what is accepted, and changes nothing about it.
            try await accept(h, refused, unverified: kind.isUnverified, outdated: true)
        }

        let unverified = harness()
        try await seed(unverified, seq: 5, listing: ["rec-a"])
        unverified.identityKeys.set(.notListed)
        let first = try await refusal(.unverified) { _ = try await unverified.service.readLiveCatalog() }
        XCTAssertNil(first.issuedAt)
        for kind in StoredCatalogRefusal.Kind.allCases {
            let refused = StoredCatalogRefusal(kind: kind, sub: sub, pointer: nil, known: KnownCatalog(), issuedAt: Self.now)
            XCTAssertEqual(refused.issuedAt, kind == .outdated ? Self.now : nil, "\(kind)")
        }
    }

    /// The refusal names its kind in a log line, and never the account.
    func testARefusalSaysItsKindAlone() async throws {
        for kind in StoredCatalogRefusal.Kind.allCases {
            let refused = StoredCatalogRefusal(kind: kind, sub: sub, pointer: nil, known: KnownCatalog())
            XCTAssertEqual("\(refused)", "\(kind)")
            XCTAssertEqual("\(CatalogTagError.storedCatalogRefused(refused))", "storedCatalogRefused(\(kind))")
            XCTAssertEqual(String(reflecting: IrohPublishError.storedCatalogRefused(refused)), "storedCatalogRefused(\(kind))")
        }
    }

    // MARK: - What is kept

    func testWhatIsKnownIsKeptPerAccountApartFromTheSignedSeq() throws {
        let storage = MemoryStorage()
        let store = CatalogSeqStore(storage: storage, key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        let digest = Data(repeating: 1, count: 32)
        func catalog(_ seq: UInt64, isEmpty: Bool = false) -> ConfirmedCatalog {
            ConfirmedCatalog(seq: seq, pointerDigest: digest, isEmpty: isEmpty)
        }
        XCTAssertEqual(store.known(sub: "A"), KnownCatalog())
        store.confirm(catalog(5), sub: "A")
        store.confirm(catalog(4), sub: "A")
        store.confirm(catalog(9, isEmpty: true), sub: "B")
        let known = KnownCatalog(newest: catalog(5))
        XCTAssertEqual(store.known(sub: "A"), known)
        XCTAssertEqual(store.known(sub: "B"), KnownCatalog(newest: catalog(9, isEmpty: true)))
        XCTAssertNil(store.highest(sub: "A"), "nothing was signed")

        // What the creator accepted is kept beside the newest, which it never replaces.
        let older = KnownCatalog.Accepted.pointer(StoredPointerID(seq: 2, digest: Data(repeating: 2, count: 32)))
        XCTAssertFalse(store.accept(older, over: KnownCatalog(newest: catalog(4)), sub: "A"), "over what isn't known")
        XCTAssertEqual(store.known(sub: "A"), known)
        for accepted in [older, .absence] {
            XCTAssertTrue(store.accept(accepted, over: store.known(sub: "A"), sub: "A"))
            XCTAssertEqual(store.known(sub: "A"), KnownCatalog(newest: catalog(5), accepted: accepted))
            XCTAssertEqual(store.known(sub: "A").floor, 5)
            store.confirm(catalog(5), sub: "A")
            XCTAssertEqual(store.known(sub: "A").accepted, accepted, "no newer one")
        }
        store.confirm(catalog(6), sub: "A")
        XCTAssertEqual(store.known(sub: "A"), KnownCatalog(newest: catalog(6)), "a newer one ends it")
        // With nothing confirmed, too.
        XCTAssertTrue(store.accept(older, over: KnownCatalog(), sub: "C"))
        XCTAssertEqual(store.known(sub: "C"), KnownCatalog(accepted: older))
        XCTAssertNil(store.known(sub: "C").floor)

        store.record(sub: "A", seq: 7)
        for sub in ["A", "C"] {
            store.forgetConfirmed(sub: sub)
            XCTAssertEqual(store.known(sub: sub), KnownCatalog())
        }
        XCTAssertEqual(store.known(sub: "B"), KnownCatalog(newest: catalog(9, isEmpty: true)))
        store.forgetConfirmed(sub: "B")
        XCTAssertEqual(storage.keys, [TestKeys.seq], "nothing is left under the key")
        XCTAssertEqual(store.highest(sub: "A"), 7)

        // What isn't such a record is none.
        for value: [String: Any] in [["seq": 5], ["seq": 0, "pointer": digest], ["seq": 5, "pointer": Data([1])],
                                     ["seq": true, "pointer": digest], ["accepted": digest], ["accepted": Data([1])],
                                     ["accepted": digest, "acceptedSeq": 0]] {
            storage.setObject(["A": value], forKey: TestKeys.confirmed)
            XCTAssertEqual(store.known(sub: "A"), KnownCatalog(), "\(value)")
        }
    }
}

/// The identity service's key set: fetched when it is needed, kept for ten minutes, and never guessed at.
final class IdentityKeySetTests: XCTestCase {
    private final class Service: Sendable {
        struct State {
            var status = 200
            var body = IdentityKeySetTests.keySet()
            var requests: [URLRequest] = []
            var now = Date(timeIntervalSince1970: 1_792_371_723)
        }

        let state = Mutex(State())
        /// Holds each request until it is opened.
        let gate: BlockingGate?

        init(gate: BlockingGate? = nil) { self.gate = gate }

        var asked: Int { state.withLock { $0.requests.count } }
        func pass(_ seconds: TimeInterval) { state.withLock { $0.now += seconds } }

        func keys() -> IdentityKeySet {
            IdentityKeySet(identityURL: TestServices.identity, transport: PublishingTransport { request in
                let (status, body) = self.state.withLock { state in
                    state.requests.append(request)
                    return (state.status, state.body)
                }
                self.gate?.pass()
                return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }, now: { self.state.withLock { $0.now } })
        }
    }

    /// A COSE_KeySet of one ES256 key: the fixture attestation's.
    private static func keySet(kid: Data = CatalogSigningFixtures.IdentityKeys.keyID) -> Data {
        let key = CatalogSigningFixtures.identityKey.publicKey.x963Representation
        return Data([0x81, 0xA6, 0x01, 0x02, 0x02, 0x40 | UInt8(kid.count)]) + kid
            + Data([0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20]) + key[1..<33] + Data([0x22, 0x58, 0x20]) + key[33..<65]
    }

    private let kid = CatalogSigningFixtures.IdentityKeys.keyID

    private func has(_ keys: IdentityKeySet, _ keyID: Data) async throws -> Bool { try await keys.key(for: keyID) != nil }

    func testTheSetIsFetchedOnceAndAgainWhenItIsOld() async throws {
        let service = Service()
        let keys = service.keys()
        for _ in 0..<3 {
            let listed = try await has(keys, kid)
            XCTAssertTrue(listed)
        }
        XCTAssertEqual(service.asked, 1)
        let request = try XCTUnwrap(service.state.withLock { $0.requests.first })
        XCTAssertEqual(request.url?.absoluteString, "https://identity.arkavo.net/.well-known/cose-keys")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.allHTTPHeaderFields ?? [:], [:], "no token")

        service.pass(599)
        _ = try await has(keys, kid)
        XCTAssertEqual(service.asked, 1)
        service.pass(1)
        _ = try await has(keys, kid)
        XCTAssertEqual(service.asked, 2)
        // A clock set back makes no set young again.
        service.pass(-3600)
        _ = try await has(keys, kid)
        XCTAssertEqual(service.asked, 3)
    }

    /// Whether each key is listed; nil when that can't be told.
    private func listed(_ keys: IdentityKeySet, _ keyID: Data) async -> Bool? { try? await has(keys, keyID) }

    /// A key that isn't listed may have been added since, which is asked at most once a minute.
    func testAKeyThatIsNotListedIsLookedForAgainOnceAMinute() async throws {
        let service = Service()
        let keys = service.keys()
        let new = Data("new".utf8)
        var listed = await listed(keys, new)
        XCTAssertEqual(listed, false)
        listed = await self.listed(keys, new)
        XCTAssertEqual(listed, false, "the set was fetched for this key")
        XCTAssertEqual(service.asked, 1)
        service.state.withLock { $0.body = Self.keySet(kid: new) }
        service.pass(60)
        listed = await self.listed(keys, new)
        XCTAssertEqual(listed, true)
        XCTAssertEqual(service.asked, 2)
        // A key taken off the list.
        listed = await self.listed(keys, kid)
        XCTAssertNil(listed)
        service.pass(60)
        listed = await self.listed(keys, kid)
        XCTAssertEqual(listed, false)
        XCTAssertEqual(service.asked, 3)
    }

    /// The identity service can have added a key since the set was fetched for another. Within the minute nobody asks
    /// again, and nothing says that the key isn't listed: what it signed isn't unverifiable, it can't be told yet.
    func testAKeyAddedSinceTheSetWasFetchedIsNotCalledUnlisted() async throws {
        let service = Service()
        let keys = service.keys()
        let new = Data("new".utf8)
        var listed = await listed(keys, kid)
        XCTAssertEqual(listed, true)
        service.state.withLock { $0.body = Self.keySet(kid: new) }
        service.pass(59)
        do {
            _ = try await has(keys, new)
            XCTFail("the older set answered for the new key")
        } catch {
            XCTAssertEqual(error as? IdentityKeySet.Unavailable, IdentityKeySet.Unavailable())
        }
        XCTAssertEqual(service.asked, 1)
        service.pass(1)
        listed = await self.listed(keys, new)
        XCTAssertEqual(listed, true)
        XCTAssertEqual(service.asked, 2)
    }

    func testASetThatCannotBeUsedThrowsAndTheNextCallAsksAgain() async throws {
        let service = Service()
        let keys = service.keys()
        _ = try await has(keys, kid)
        service.pass(600)
        let failures: [(String, Int, Data)] = [
            ("a server error", 503, Data()), ("another success", 204, Self.keySet()), ("a redirect", 302, Self.keySet()),
            ("no key set", 200, Data("[]".utf8)), ("too many bytes", 200, Data(repeating: 0, count: 65_537)),
        ]
        for (context, status, body) in failures {
            service.state.withLock { ($0.status, $0.body) = (status, body) }
            do {
                _ = try await has(keys, kid)
                XCTFail("\(context): the old set was used")
            } catch {
                XCTAssertEqual(error as? IdentityKeySet.Unavailable, IdentityKeySet.Unavailable(), context)
            }
        }
        service.state.withLock { ($0.status, $0.body) = (200, Self.keySet()) }
        let listed = try await has(keys, kid)
        XCTAssertTrue(listed)
        XCTAssertEqual(service.asked, 2 + failures.count)
    }

    func testCallersAtTheSameTimeShareOneRequest() async throws {
        let gate = BlockingGate()
        gate.close()
        let service = Service(gate: gate)
        let keys = service.keys()
        let kid = kid
        let first = Task { try await keys.key(for: kid) != nil }
        let arrived = expectation(description: "the request is out")
        gate.arrivals.notify(at: 1) { arrived.fulfill() }
        await fulfillment(of: [arrived], timeout: 5)
        let others = (0..<8).map { _ in Task { try await keys.key(for: kid) != nil } }
        gate.open()
        let answered = try await first.value
        XCTAssertTrue(answered)
        for other in others {
            let answered = try await other.value
            XCTAssertTrue(answered)
        }
        XCTAssertEqual(service.asked, 1)
    }
}

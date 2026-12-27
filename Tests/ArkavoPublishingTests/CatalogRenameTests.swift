import ArkavoCatalog
import OpenTDFKit
import XCTest
@testable import ArkavoPublishing

/// Another title for a listed recording: what a title may hold, and the one catalog update that changes it and nothing else.
final class CatalogRenameTests: CatalogTagServiceTestCase {
    @discardableResult
    private func rename(_ h: Harness, _ contentID: String, to title: String) async throws -> Bool {
        let log = h.phases
        return try await h.service.rename(contentID: contentID, title: try XCTUnwrap(RecordingTitle(title)), for: sub,
                                   phase: { await log.append($0) })
    }

    // MARK: - What a title may hold

    private func title(_ raw: String, file: StaticString = #filePath, line: UInt = #line) throws -> RecordingTitle {
        try XCTUnwrap(RecordingTitle(raw), file: file, line: line)
    }

    func testATitleIsOneTrimmedLineOfReadableText() throws {
        XCTAssertEqual(try title("  Big Buck Bunny \n").text, "Big Buck Bunny")
        XCTAssertEqual(try title("Part 1\nPart 2\r\nPart 3\u{2028}Part 4").text, "Part 1 Part 2 Part 3 Part 4")
        XCTAssertEqual(try title("Laun\u{7}ch \u{202E}Day\u{2066}\t2").text, "Launch Day2", "controls and bidi overrides go")
        XCTAssertEqual(try title("Ünïcode 日本語 👩‍👩‍👧").text, "Ünïcode 日本語 👩‍👩‍👧")
        for nothing in ["", "   ", "\n\t", "\u{202E}", "\u{200B}\u{200D}", "\u{00A0}"] {
            XCTAssertNil(RecordingTitle(nothing), nothing.debugDescription)
        }
    }

    func testATitleIsCutToTheCatalogsLimits() throws {
        XCTAssertEqual(try title(String(repeating: "a", count: 300)).text.count, 200)
        // 200 characters of 25 bytes are over a catalog title's limit: cut at a character boundary.
        let family = "👨‍👩‍👧‍👦"
        let long = try title(String(repeating: family, count: 200)).text
        XCTAssertLessThanOrEqual(long.utf8.count, CatalogField.maxTitleBytes)
        XCTAssertTrue(long.allSatisfy { String($0) == family }, "no character is cut in two")
        XCTAssertEqual(CatalogField.truncatedTitle(long), long, "what the title holds, the catalog takes as it is")
    }

    func testTheFieldKeepsSpacesWhileTypingAndNothingATitleMayNotHold() {
        XCTAssertEqual(RecordingTitle.fieldText("Launch "), "Launch ")
        XCTAssertEqual(RecordingTitle.fieldText(""), "")
        XCTAssertEqual(RecordingTitle.fieldText("a\nb"), "a b")
        let once = RecordingTitle.fieldText(String(repeating: "é\n", count: 400))
        XCTAssertEqual(RecordingTitle.fieldText(once), once, "filtering again changes nothing, so typing settles")
    }

    // MARK: - The update

    func testARenameChangesTheTitleInOneUpdateAndNothingElse() async throws {
        let h = harness()
        // Published a while ago, at a later version, with another entry beside it.
        let published = Self.now.addingTimeInterval(-86_400 * 30)
        let old = try await CatalogFixtures.entry("rec-a", version: 3, hash: CatalogFixtures.hashB, size: 77,
                                                  title: "Big Buck Bunny - https://example.com",
                                                  attributeFQNs: [CatalogFixtures.campaignFQN, CatalogFixtures.tierFQN],
                                                  at: published)
        let other = try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashC, title: "Other")
        let envelope = try await CatalogFixtures.envelope([old, other])
        await h.stub.setPointer(seq: 6, envelope: envelope)
        let before = try await CatalogFixtures.metadata(of: old)

        try await rename(h, "rec-a", to: "Big Buck Bunny")

        // One read, one signature, one conditional PUT: no other request of any kind.
        let lines = await lines(h)
        XCTAssertEqual(lines, ["GET /v2/catalogs/\(sub)", documentLine(envelope), "GET /v2/catalogs/\(sub)",
                               "PUT /v2/catalogs/\(sub)"])
        XCTAssertEqual(h.fake.prompts.count, 1)
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving])
        let put = try unwrapped(await v2Puts(h).last)
        XCTAssertEqual(put.headers["If-Match"], #""6""#)

        let catalog = try await put.sentCatalog()
        XCTAssertEqual(catalog.entries.map(\.contentID), ["rec-a", "rec-b"])
        XCTAssertEqual(catalog.entries[1], other, "the other entry and its metadata, byte for byte")
        let renamed = catalog.entries[0]
        XCTAssertEqual(renamed.version, 3)
        XCTAssertEqual(renamed.payloadHash, CatalogFixtures.hashB)
        XCTAssertEqual(renamed.payloadSize, 77)
        let after = try await CatalogFixtures.metadata(of: renamed)
        XCTAssertEqual(after, CatalogEntryMetadata(
            contentID: before.contentID, version: before.version, payloadHash: before.payloadHash, title: "Big Buck Bunny",
            publishedAt: before.publishedAt, attributeFQNs: after.attributeFQNs))
        XCTAssertEqual(after.publishedAt, published)

        // Sealed as a listing would be: under the recording's own policy, and an envelope that keeps its attribute and KAS.
        let policy = try CatalogFixtures.policy(of: renamed.metadata)
        let body = try JSONSerialization.data(withJSONObject: XCTUnwrap(policy["body"]), options: [.sortedKeys, .withoutEscapingSlashes])
        XCTAssertEqual(body, try CatalogFixtures.body(of: CatalogFixtures.recordingManifest))
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN])
        XCTAssertEqual(h.sealer.envelopeSeals.map(\.policy.kasURL), [CatalogFixtures.kasURL])
    }

    func testARenameWritesTheEntryAPublishOfTheSameRecordingWouldWrite() async throws {
        let published = harness()
        try await upsert(published, publication(policyID, title: "Final cut"))
        let renamed = harness()
        try await upsert(renamed, publication(policyID, title: "Draft"))
        try await rename(renamed, policyID, to: "Final cut")

        let expected = try unwrapped(try await published.stub.currentCatalog()?.entries.first)
        let entry = try unwrapped(try await renamed.stub.currentCatalog()?.entries.first)
        XCTAssertEqual(entry.contentID, expected.contentID)
        XCTAssertEqual(entry.version, expected.version)
        XCTAssertEqual(entry.payloadHash, expected.payloadHash)
        XCTAssertEqual(entry.payloadSize, expected.payloadSize)
        assertEqual(try await CatalogFixtures.metadata(of: entry), try await CatalogFixtures.metadata(of: expected),
                    "every field of the metadata, the attributes included")
    }

    func testARenameOfAnUnlistedRecordingOrToTheSameTitleSignsNothing() async throws {
        let h = harness()
        try await seed(h, seq: 2, listing: ["rec-a"])
        assertEqual(try await rename(h, "rec-gone", to: "New"), false)
        assertEqual(try await rename(h, "rec-a", to: "Studio session"), false)
        await assertNothingSigned(h)
        XCTAssertTrue(h.sealer.metadataSeals.isEmpty)

        let empty = harness()
        try await rename(empty, "rec-a", to: "New")
        await assertNothingSigned(empty, "no catalog")
    }

    func testARenameForAnotherAccountAsksNothing() async throws {
        let h = harness()
        try await seed(h, seq: 2, listing: ["rec-a"])
        let new = try title("New")
        await expect(.notAuthenticated) { try await h.service.rename(contentID: "rec-a", title: new, for: "arkavo:other") }
        let sent = await lines(h)
        XCTAssertEqual(sent, [])
    }

    func testARenameKeepsTheEnvelopesAudienceWhateverTheAccountsIsNow() async throws {
        // The campaign is gone from the token, so a publish is refused, and a rename still is not.
        let h = harness()
        try await seed(h, seq: 2, listing: ["rec-a", "rec-b"])
        h.credentials.campaign = nil
        try await rename(h, "rec-a", to: "New")
        XCTAssertEqual(try lastEnvelopeAttributes(h), [CatalogFixtures.campaignFQN])
        let entries = try unwrapped(try await h.stub.currentCatalog()).entries
        XCTAssertEqual(entries.map(\.contentID), ["rec-a", "rec-b"])
        assertEqual(try await CatalogFixtures.metadata(of: entries[0]).title, "New")
    }

    func testARenameIsMadeAgainOnTheCatalogAnotherDeviceSaved() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        await h.stub.raceNextV2Put(seq: 4, envelope: try await CatalogFixtures.envelope(listing: ["rec-a", "rec-x"]))
        assertEqual(try await rename(h, "rec-a", to: "New"), true)
        let entries = try unwrapped(try await h.stub.currentCatalog()).entries
        XCTAssertEqual(entries.map(\.contentID), ["rec-a", "rec-x"], "the other device's change is kept")
        assertEqual(try await CatalogFixtures.metadata(of: entries[0]).title, "New")

        // Removed from the other device meanwhile: it stays removed.
        let removed = harness()
        try await seed(removed, seq: 3, listing: ["rec-a", "rec-b"])
        await removed.stub.raceNextV2Put(seq: 4, envelope: try await CatalogFixtures.envelope(listing: ["rec-b"]))
        assertEqual(try await rename(removed, "rec-a", to: "New"), false, "nothing was changed in the end")
        let left = try unwrapped(try await removed.stub.currentCatalog()).entries.map(\.contentID)
        XCTAssertEqual(left, ["rec-b"])
    }

    /// The prepare and the commit apart, as an app may run them: nothing is resolved to a listing.
    func testAPreparedRenameListsNothing() async throws {
        let h = harness()
        try await seed(h, seq: 2, listing: ["rec-a"])
        let prepared = try await prepare(h, .rename(contentID: "rec-a", title: try title("New")))
        XCTAssertNil(prepared.listing)
        XCTAssertFalse(prepared.isAlreadyListed)
        try await commit(h, prepared)
        let entry = try unwrapped(try await h.stub.currentCatalog()?.entries.first)
        assertEqual(try await CatalogFixtures.metadata(of: entry).title, "New")
    }

    // MARK: - What stops one

    func testARenameIsHeldByThePublishGateAndMendsObsoleteMetadata() async throws {
        let other = try await markedCatalog()
        await expect(.obsoleteCryptoListed(count: 1), "another entry is marked") { try await rename(other, "rec-a", to: "New") }
        await assertNothingSigned(other)

        // The recording itself is RSA-wrapped: it has to be protected again.
        await expect(.obsoleteArchive, "its own archive") { try await rename(other, "rec-old", to: "New") }
        await assertNothingSigned(other)

        // Only its metadata is: a rename seals it again with ML-KEM-1024.
        let own = harness()
        await own.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-a", legacyRSAMetadata: true),
        ]))
        try await rename(own, "rec-a", to: "New")
        let entry = try unwrapped(try await own.stub.currentCatalog()?.entries.first)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: try CatalogTDF.manifestJSON(of: entry.metadata)), .postQuantum)
    }

    func testARenameNeedsTheRecordingsManifestAndItsOwnMetadata() async throws {
        let hash = String(repeating: "76", count: 32)
        let archives = FakeArchives()
        let h = harness(archives: archives)
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-x", hash: hash, title: "Elsewhere"),
        ]))
        await expect(.missingManifest(contentID: "rec-x", title: "Elsewhere")) { try await rename(h, "rec-x", to: "New") }
        await assertNothingSigned(h)
        // Its archive is on this device: the manifest comes from there, as for a publish, and is kept.
        archives.set("rec-x", hash: hash, manifest: CatalogFixtures.recordingManifest)
        try await rename(h, "rec-x", to: "New")
        XCTAssertEqual(h.fake.prompts.count, 1)
        archives.remove("rec-x")
        try await rename(h, "rec-x", to: "Newer")
        XCTAssertEqual(h.fake.prompts.count, 2)
    }

    /// A catalog that lists `entry` and `rec-b`.
    private func beside(_ entry: ArkavoCatalog.CreatorCatalog.Entry) async throws -> Harness {
        let h = harness()
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope([
            entry, try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB),
        ]))
        return h
    }

    /// What an entry says can't be written again unless it was read whole. That is about this entry, never the catalog.
    func testAnEntryThatCannotBeReadWholeKeepsItsTitleAndLeavesTheCatalogAlone() async throws {
        let entry = try await CatalogFixtures.entry("rec-a")
        let plaintext = try await CatalogTestKAS.plaintext(of: entry.metadata)
        var newer = try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        newer["example"] = "of a newer app"
        let extraKey = ArkavoCatalog.CreatorCatalog.Entry(
            contentID: entry.contentID, version: entry.version, payloadHash: entry.payloadHash, payloadSize: entry.payloadSize,
            metadata: try await CatalogTestKAS.seal(
                JSONSerialization.data(withJSONObject: newer, options: [.sortedKeys, .withoutEscapingSlashes]),
                policy: CatalogTDFPolicy(body: CatalogFixtures.body(of: CatalogFixtures.recordingManifest),
                                         kasURL: CatalogFixtures.kasURL),
                mimeType: CatalogEntryMetadata.mimeType))
        let denied = try await beside(entry)
        denied.sealer.failOpens(of: entry.metadata, with: KASRewrapError.accessDenied("forbidden"))
        let cases = [
            ("another recording's", try await beside(CatalogFixtures.entry("rec-a", metadataContentID: "rec-other"))),
            ("a key this version doesn't know", try await beside(extraKey)),
            ("denied", denied),
        ]
        for (label, h) in cases {
            await expect(.entryUnopenable, label) { try await rename(h, "rec-a", to: "New") }
            await assertNothingSigned(h, label)
            XCTAssertTrue(h.sealer.seals.isEmpty, label)
            // The rest of the catalog can still be changed, and this entry removed.
            try await rename(h, "rec-b", to: "New")
            try await remove(h, "rec-a")
            let left = try unwrapped(try await h.stub.currentCatalog()).entries.map(\.contentID)
            XCTAssertEqual(left, ["rec-b"], label)
        }
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.entryUnopenable), .entryUnopenable)
    }

    /// A key server that gives no answer about the entry, or refuses the token, says nothing of the entry.
    func testAKeyServerThatDoesNotJudgeTheEntryIsNoUnopenableEntry() async throws {
        let entry = try await CatalogFixtures.entry("rec-a")
        for failure in [URLError(.notConnectedToInternet), KASRewrapError.httpError(503, "unavailable")] as [any Error] {
            let h = try await beside(entry)
            h.sealer.failOpens(of: entry.metadata, with: failure)
            do {
                try await rename(h, "rec-a", to: "New")
                XCTFail("\(failure): expected the failure")
            } catch {
                XCTAssertNil(error as? CatalogTagError, "\(error)")
                XCTAssertEqual(IrohPublishError(catalogError: error), .serviceUnreachable)
            }
            XCTAssertEqual(h.sealer.opens.count, 2, "the envelope opened")
            await assertNothingSigned(h)
        }
        let refused = try await beside(entry)
        refused.sealer.failOpens(of: entry.metadata, with: KASRewrapError.authenticationFailed("expired"))
        await expect(.catalogUnopenable, "as for the envelope") { try await rename(refused, "rec-a", to: "New") }
        await assertNothingSigned(refused)
    }

    /// The envelope and the recording can name the one key server differently; each keeps its own.
    func testARenameKeepsTheKeyServerTheEnvelopeNames() async throws {
        let h = harness()
        let envelopeKAS = CatalogFixtures.kasURL + "/kas"
        let document = try ArkavoCatalog.CreatorCatalog(owner: sub, entries: [try await CatalogFixtures.entry("rec-a")]).encoded()
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(document: document, kasURL: envelopeKAS))
        try await rename(h, "rec-a", to: "New")
        XCTAssertEqual(h.sealer.envelopeSeals.map(\.policy.kasURL), [envelopeKAS])
        XCTAssertEqual(h.sealer.metadataSeals.map(\.policy.kasURL), [CatalogFixtures.kasURL])
    }

    /// The recording is listed already, whatever refuses its rename.
    func testARefusedRenameNamesAListedRecording() async throws {
        let h = harness()
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashB, title: "Draft"),
        ]))
        try h.manifests.store(CatalogFixtures.creatorManifest, for: CatalogFixtures.hashB)
        await expect(.recordingLacksCampaign(title: "New", listed: true)) { try await rename(h, "rec-a", to: "New") }
        XCTAssertEqual(h.sealer.metadataSeals.count, 1, "the check judges it, after its metadata's seal")

        // A policy that names no audience at all is refused before one.
        try h.manifests.store(CatalogFixtures.recordingManifest(attributes: []), for: CatalogFixtures.hashB)
        await expect(.recordingLacksCampaign(title: "New", listed: true)) { try await rename(h, "rec-a", to: "New") }
        XCTAssertEqual(h.sealer.metadataSeals.count, 1)
        await assertNothingSigned(h)
    }

    func testARenameIsNeitherAListingNorARemoval() throws {
        let rename = CatalogChange.rename(contentID: "rec-a", title: try title("New"))
        XCTAssertFalse(rename.isListing)
        XCTAssertFalse(rename.isRemoval)
        XCTAssertNil(rename.publication)
    }
}

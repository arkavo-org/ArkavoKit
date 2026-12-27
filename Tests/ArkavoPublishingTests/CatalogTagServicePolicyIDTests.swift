import ArkavoCatalog
import OpenTDFKit
import XCTest
@testable import ArkavoPublishing

/// Listing a recording under its Policy ID, replacing its earlier entry, the node's refusals of one entry, and the check
/// for entries with obsolete crypto.
final class CatalogTagServicePolicyIDTests: CatalogTagServiceTestCase {
    // MARK: - Policy IDs

    func testAPolicyIDIsListedAtVersionOne() async throws {
        let h = harness()
        try await seed(h, seq: 2, listing: ["rec-a"])
        await h.stub.setRecordingPolicyID(policyID, payloadHash: CatalogFixtures.hashB)

        let listing = try await h.service.upsert(publication(policyID, hash: CatalogFixtures.hashB))

        XCTAssertEqual(listing, CatalogListingResult(contentID: policyID))
        let sent = try unwrapped(try await v2Puts(h).last?.sentCatalog())
        XCTAssertEqual(Set(sent.entries.map(\.contentID)), ["rec-a", policyID])
        let entry = try XCTUnwrap(sent.entry(contentID: policyID))
        XCTAssertEqual(entry.version, 1)
        XCTAssertEqual(entry.payloadHash, CatalogFixtures.hashB)
        let metadata = try await CatalogFixtures.metadata(of: entry)
        XCTAssertEqual(metadata.version, 1)
        XCTAssertTrue(metadata.isBound(to: entry))
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 3, "the node, which applies the same rule, took it")
    }

    func testAPayloadListedUnderAnyContentIDStaysAsItIs() async throws {
        // The same TDF is listed under its file-name id: nothing is signed, and the update resolves to that entry.
        let h = harness()
        let envelope = try await seed(h, seq: 1, listing: ["rec-other", "rec-a"], hashes: [CatalogFixtures.hashC, CatalogFixtures.hashA])
        let prepared = try await prepare(h, .list(publication(policyID, replacing: ["rec-a"])))
        XCTAssertEqual(prepared.listing, CatalogListingResult(contentID: "rec-a"), "the entry that lists it, kept, not replaced")
        try await commit(h, prepared)
        XCTAssertEqual(prepared.listing?.contentID, "rec-a")
        await assertNothingSigned(h)
        XCTAssertTrue(h.sealer.seals.isEmpty)
        let lines = await h.stub.requests.map(\.line)
        XCTAssertEqual(lines, ["GET /v2/catalogs/\(sub)", documentLine(envelope), "GET /v2/catalogs/\(sub)"])

        // Listed under its Policy ID and under another contentID: its own entry is the one it resolves to.
        let both = harness()
        try await seed(both, seq: 1, listing: ["rec-a", policyID])
        let listing = try await both.service.upsert(publication(policyID))
        XCTAssertEqual(listing?.contentID, policyID)
        await assertNothingSigned(both, "both")

        // With file-name ids, the same payload under another id is a second entry.
        let named = harness()
        try await seed(named, seq: 1, listing: ["rec-a"])
        let second = try await named.service.upsert(publication("rec-b"))
        XCTAssertEqual(second, CatalogListingResult(contentID: "rec-b"))
        let listed = try await putContentIDs(named)
        XCTAssertEqual(listed, [["rec-a", "rec-b"]])
    }

    func testAUUIDShapedContentIDThatIsNotItsManifestsPolicyIDIsRefusedBeforeAnySeal() async throws {
        let upper = policyID.uppercased()
        let uppercaseManifest = CatalogFixtures.recordingManifest(attributes: [CatalogFixtures.campaignFQN], policyID: upper)
        let noPolicyID = CatalogFixtures.recordingManifest(
            attributes: [CatalogFixtures.campaignFQN], policyID: "rec-0123456789abcdef0123456789abcdef")
        // A writer lists lowercase only: an uppercase contentID is refused whatever the manifest's own case.
        let refused: [(String, CatalogPublication)] = [
            ("another recording's Policy ID", publication(CatalogFixtures.otherPolicyID, hash: CatalogFixtures.hashB)),
            ("an uppercase contentID", publication(upper, hash: CatalogFixtures.hashB)),
            ("an uppercase contentID, as its manifest writes it", publication(upper, hash: CatalogFixtures.hashB, manifest: uppercaseManifest)),
            ("a manifest without a Policy ID", publication(policyID, hash: CatalogFixtures.hashB, manifest: noPolicyID)),
        ]
        for (reason, listed) in refused {
            let h = harness()
            try await seed(h, seq: 1, listing: ["rec-a"])
            await expect(.notPolicyID(contentID: listed.contentID), reason) { try await upsert(h, listed) }
            await assertNothingSigned(h, reason)
            XCTAssertTrue(h.sealer.seals.isEmpty, "\(reason): sealed")
        }

        // The refusal is a publication's alone: an entry the rule would refuse can still be removed, alone or with the
        // rest. The catalog's check (`CatalogPublicationCheck`) applies the same rules to every entry, and a removal is
        // not refused for the entries it keeps: two refused entries are removed one at a time.
        let h = harness()
        try await seed(h, seq: 1, listing: ["rec-a", upper, CatalogFixtures.otherPolicyID])
        try await remove(h, upper)
        try await remove(h, CatalogFixtures.otherPolicyID)
        let left = try await putContentIDs(h)
        XCTAssertEqual(left.map { Set($0) }, [["rec-a", CatalogFixtures.otherPolicyID], ["rec-a"]])
        // A removal of a sound entry goes on too, whatever it keeps: the node decides, as it does for any catalog.
        let keeping = harness()
        try await seed(keeping, seq: 1, listing: ["rec-a", upper, CatalogFixtures.otherPolicyID])
        try await remove(keeping, "rec-a")
        let kept = try await putContentIDs(keeping)
        XCTAssertEqual(kept.map { Set($0) }, [[upper, CatalogFixtures.otherPolicyID]])
        let emptied = harness()
        try await seed(emptied, seq: 1, listing: [upper])
        let removed = try await emptied.service.removeAll()
        XCTAssertTrue(removed)
    }

    func testAManifestWithAnUppercaseUUIDIsListedUnderItsLowercasePolicyID() async throws {
        // Another writer's manifest carries its uuid in uppercase. A reader lowercases it at once, so the entry is
        // listed under the lowercase Policy ID, which is what the node compares with.
        let uppercaseManifest = CatalogFixtures.recordingManifest(
            attributes: [CatalogFixtures.campaignFQN], policyID: policyID.uppercased())
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: uppercaseManifest), policyID)
        let h = harness()
        try await seed(h, seq: 2, listing: ["rec-a"])
        await h.stub.setRecordingPolicyID(policyID.uppercased(), payloadHash: CatalogFixtures.hashB)

        let listing = try await h.service.upsert(publication(policyID, hash: CatalogFixtures.hashB, manifest: uppercaseManifest))

        XCTAssertEqual(listing, CatalogListingResult(contentID: policyID))
        let sent = try unwrapped(try await v2Puts(h).last?.sentCatalog())
        XCTAssertEqual(Set(sent.entries.map(\.contentID)), ["rec-a", policyID], "lowercase in the catalog")
        let body = try unwrapped(try await v2Puts(h).last?.putBody())
        XCTAssertEqual(Set(body.indexContentIDs), ["rec-a", policyID], "and in the node's index")
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 3, "the node took it")

        // A catalog that lists the uppercase form of the same id, as another writer might have sent it, refuses a
        // publish of another recording before anything is signed or sent: the node would answer 422
        // `entry <contentID> is not its recording's policy ID`. The refusal names that recording, never its id.
        let refusing = harness()
        try await seed(refusing, seq: 1, listing: [policyID.uppercased()], hashes: [CatalogFixtures.hashB])
        await expect(.listedEntryRefused(title: nil), "uppercase entry, its recording not on this device") {
            try await upsert(refusing, publication("rec-b", hash: CatalogFixtures.hashC))
        }
        await assertNothingSigned(refusing, "uppercase entry")
    }

    func testAPublishOntoACatalogWithAnEntryThatBreaksAPolicyIDRuleNamesItsRecordingAndARemovalGoesOn() async throws {
        let noPolicyID = CatalogFixtures.recordingManifest(
            attributes: [CatalogFixtures.campaignFQN], policyID: "rec-0123456789abcdef0123456789abcdef")
        // Each catalog lists rec-a and one entry the check's Policy ID rules refuse: another recording's Policy ID, a
        // Policy ID at version 2, and a file-name entry whose recording has no Policy ID.
        typealias Listed = (reason: String, entry: ArkavoCatalog.CreatorCatalog.Entry, manifest: Data, archiveName: String)
        let cases: [Listed] = [
            ("not its recording's Policy ID",
             try await CatalogFixtures.entry(CatalogFixtures.otherPolicyID, hash: CatalogFixtures.hashB),
             CatalogFixtures.recordingManifest, policyID),
            ("a Policy ID at version 2",
             try await CatalogFixtures.entry(policyID, version: 2, hash: CatalogFixtures.hashB),
             CatalogFixtures.recordingManifest, policyID),
            ("a recording without a Policy ID",
             try await CatalogFixtures.entry("rec-x", hash: CatalogFixtures.hashB, manifest: noPolicyID),
             noPolicyID, "rec-x"),
        ]
        for listed in cases {
            // The recording is on this device: the refusal names it by the app's title.
            let archives = FakeArchives([listed.archiveName: (CatalogFixtures.hashB, listed.manifest)])
            archives.setTitle("Harbour lights", of: listed.archiveName)
            let h = harness(archives: archives)
            try h.manifests.store(listed.manifest, for: CatalogFixtures.hashB)
            let entries = [try await CatalogFixtures.entry("rec-a"), listed.entry]
            await h.stub.setPointer(seq: 1, envelope: try await CatalogFixtures.envelope(entries))

            await expect(.listedEntryRefused(title: "Harbour lights"), listed.reason) {
                try await upsert(h, publication("rec-b", hash: CatalogFixtures.hashC))
            }
            await assertNothingSigned(h, listed.reason)

            // Its recording gone from this device: no title.
            archives.remove(listed.archiveName)
            await expect(.listedEntryRefused(title: nil), "\(listed.reason), recording gone") {
                try await upsert(h, publication("rec-b", hash: CatalogFixtures.hashC))
            }
            await assertNothingSigned(h, "\(listed.reason), recording gone")

            // A removal is never refused here for an entry it keeps: the catalog goes to the node, which decides. This
            // node knows no recording's Policy ID, so it refuses only the version it can read from the entry itself.
            if listed.entry.version == 1 {
                try await remove(h, "rec-a")
            } else {
                await expect(.httpFailure(422, "entry \(listed.entry.contentID): a policy ID's version is 1"), listed.reason) {
                    try await remove(h, "rec-a")
                }
            }
            // Removing the entry itself clears it, and the publish goes through.
            try await remove(h, listed.entry.contentID)
            let after = try await h.stub.currentCatalog()?.entries.map(\.contentID)
            XCTAssertEqual(after, listed.entry.version == 1 ? [] : ["rec-a"], listed.reason)
            try await upsert(h, publication("rec-b", hash: CatalogFixtures.hashC))
        }

        // The recording being published breaking the rule is not another entry's fault: it reads as its own
        // Policy ID refusal.
        let own = harness()
        try await seed(own, seq: 1, listing: ["rec-a"])
        await expect(.notPolicyID(contentID: "rec-new"), "the publication's own recording has no Policy ID") {
            try await upsert(own, publication("rec-new", hash: CatalogFixtures.hashC, manifest: noPolicyID))
        }
        await assertNothingSigned(own, "the publication's own recording has no Policy ID")

        // It maps to the same refusal, with the title or without one.
        let named = IrohPublishError(catalogError: CatalogTagError.listedEntryRefused(title: "Harbour lights"),
                                     publication: publication(policyID, hash: CatalogFixtures.hashC))
        XCTAssertEqual(named, .listedEntryRefused(title: "Harbour lights"))
        let gone = IrohPublishError(catalogError: CatalogTagError.listedEntryRefused(title: nil))
        XCTAssertEqual(gone, .listedEntryRefused(title: nil))
        // A title is a recording's: it reaches no log.
        XCTAssertEqual("\(named)", "listedEntryRefused(hasTitle: true)")
        XCTAssertEqual("\(CatalogTagError.listedEntryRefused(title: "Harbour lights"))", "listedEntryRefused(hasTitle: true)")
        XCTAssertEqual("\(gone)", "listedEntryRefused(hasTitle: false)")
    }

    func testAPolicyIDListedWithAnotherPayloadIsRefusedNeverGivenAHigherVersion() async throws {
        let h = harness()
        try await seed(h, seq: 1, listing: [policyID])

        await expect(.policyIDTaken(contentID: policyID)) {
            try await upsert(h, publication(policyID, hash: CatalogFixtures.hashB))
        }

        await assertNothingSigned(h)
        XCTAssertTrue(h.sealer.seals.isEmpty)
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.policyIDTaken(contentID: policyID)), .invalidPolicyID)
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.notPolicyID(contentID: policyID)), .invalidPolicyID)
    }

    func testAPublishingDenialKeepsItsReasonAndNoOtherRefusalHasOne() {
        func failure(_ status: Int, _ body: String) -> CatalogTagError { CatalogTagService.failure(status, Data(body.utf8)) }
        func denied(_ reason: String) -> CatalogTagError { failure(403, #"{"error":"publishing not permitted"\#(reason)}"#) }
        XCTAssertEqual(denied(#","reason":"device""#), .publishingNotPermitted(.device))
        XCTAssertEqual(denied(#","reason":"creator_membership""#), .publishingNotPermitted(.creatorMembership))
        XCTAssertEqual(denied(#","reason":"denied""#), .publishingNotPermitted(.denied))
        // No reason, a code the module doesn't know, another case of a known one, and a reason that is not a string.
        for reason in ["", #","reason":"tier""#, #","reason":"Device""#, #","reason":7"#, #","reason":null"#, #","reason":["device"]"#] {
            XCTAssertEqual(denied(reason), .publishingNotPermitted(.denied), reason)
        }
        XCTAssertEqual(failure(403, "publishing not permitted"), .publishingNotPermitted(.denied), "a body that is not JSON")
        // Only a 403 with exactly that error is a denial, and a `reason` on any other refusal changes nothing.
        XCTAssertEqual(failure(401, #"{"error":"publishing not permitted","reason":"device"}"#),
                       .httpFailure(401, "publishing not permitted"))
        for error in ["publishing suspended", "publishing entitlement required", "content is blocked", "publishing not permitted."] {
            XCTAssertEqual(failure(403, #"{"error":"\#(error)","reason":"device"}"#), .httpFailure(403, error), error)
        }
        XCTAssertEqual(failure(403, #"{"error":"recording belongs to another account","reason":"device","contentIDs":["a"]}"#),
                       .recordingOwnedByAnotherAccount(contentIDs: ["a"]))

        // What each maps to, at a publish and at a removal alike.
        let listed = CatalogFixtures.publication(CatalogFixtures.policyID)
        for publication in [listed, nil] {
            func mapped(_ error: CatalogTagError) -> IrohPublishError { IrohPublishError(catalogError: error, publication: publication) }
            XCTAssertEqual(mapped(.publishingNotPermitted(.device)), .deviceNotVerified)
            XCTAssertEqual(mapped(.publishingNotPermitted(.creatorMembership)), .entitlementRequired)
            XCTAssertEqual(mapped(.publishingNotPermitted(.denied)), .notAccepted)
            XCTAssertEqual(mapped(.httpFailure(403, "publishing entitlement required")), .entitlementRequired)
            XCTAssertEqual(mapped(.httpFailure(403, "publishing suspended")), .suspended)
        }
        XCTAssertEqual("\(CatalogTagError.publishingNotPermitted(.device))", "publishingNotPermitted(device)")
    }

    func testTheNodesOwnerManifestAndBlockRefusalsMapByWhatTheyName() {
        let policyID = CatalogFixtures.policyID
        let listed = CatalogFixtures.publication(policyID, hash: CatalogFixtures.hashB, title: "Old take")
        func mapped(_ error: CatalogTagError, _ publication: CatalogPublication?) -> IrohPublishError {
            IrohPublishError(catalogError: error, publication: publication)
        }
        // Another account's recording: the one published is named when its entry is among those refused.
        XCTAssertEqual(mapped(.recordingOwnedByAnotherAccount(contentIDs: ["rec-a", policyID]), listed),
                       .recordingBelongsToAnotherAccount(title: "Old take"))
        XCTAssertEqual(mapped(.recordingOwnedByAnotherAccount(contentIDs: ["rec-a"]), listed), .otherEntryRefused)
        XCTAssertEqual(mapped(.recordingOwnedByAnotherAccount(contentIDs: [policyID.uppercased()]), listed), .otherEntryRefused,
                       "byte for byte")
        XCTAssertEqual(mapped(.recordingOwnedByAnotherAccount(contentIDs: []), listed), .otherEntryRefused, "nothing named")
        XCTAssertEqual(mapped(.recordingOwnedByAnotherAccount(contentIDs: [policyID]), nil), .otherEntryRefused, "a removal")
        // A recording with no owner: pushed again only when it is the one published.
        XCTAssertEqual(mapped(.recordingHasNoOwner(contentIDs: [policyID]), listed), .recordingHasNoOwner)
        XCTAssertEqual(mapped(.recordingHasNoOwner(contentIDs: ["rec-a"]), listed), .otherEntryRefused)
        XCTAssertEqual(mapped(.recordingHasNoOwner(contentIDs: []), listed), .otherEntryRefused)
        XCTAssertEqual(mapped(.recordingHasNoOwner(contentIDs: [policyID]), nil), .otherEntryRefused, "a removal")
        // A manifest the node didn't store, by the payload hash it names.
        XCTAssertEqual(mapped(.httpFailure(422, "payload \(CatalogFixtures.hashB) manifest is not stored"), listed), .manifestNotStored)
        XCTAssertEqual(mapped(.httpFailure(422, "payload \(CatalogFixtures.hashC) manifest is not stored"), listed), .otherEntryRefused)
        XCTAssertEqual(mapped(.httpFailure(422, "payload \(CatalogFixtures.hashB) manifest is not stored"), nil), .otherEntryRefused)
        XCTAssertEqual(mapped(.httpFailure(404, "payload \(CatalogFixtures.hashB) manifest is not stored"), listed), .notAccepted)
        // A manifest the node stored and can't read is repaired the same way.
        XCTAssertEqual(mapped(.httpFailure(422, "payload \(CatalogFixtures.hashB) manifest is unreadable"), listed), .manifestNotStored)
        XCTAssertEqual(mapped(.httpFailure(422, "payload \(CatalogFixtures.hashC) manifest is unreadable"), listed), .otherEntryRefused)
        // Blocked content names no entry, at a publish and at a removal alike.
        XCTAssertEqual(mapped(.httpFailure(403, "content is blocked"), listed), .contentBlocked)
        XCTAssertEqual(mapped(.httpFailure(403, "content is blocked"), nil), .contentBlocked)
        XCTAssertEqual(mapped(.httpFailure(422, "content is blocked"), listed), .notAccepted, "only the node's 403")
        // The entitlement and suspension 403s are still their own.
        XCTAssertEqual(mapped(.httpFailure(403, "publishing suspended"), listed), .suspended)
        // A log line names the case, never a title or an id.
        XCTAssertEqual("\(CatalogTagError.recordingHasNoOwner(contentIDs: ["rec-a"]))", "recordingHasNoOwner")
        XCTAssertEqual("\(mapped(.recordingOwnedByAnotherAccount(contentIDs: [policyID]), listed))", "recordingBelongsToAnotherAccount")
    }

    func testTheNodesPolicyIDRefusalsHaveTheirOwnErrors() async throws {
        // The node holds another recording under the payload hash: it refuses the entry, and the refusal has its own
        // error.
        let h = harness()
        await h.stub.setRecordingPolicyID(CatalogFixtures.otherPolicyID, payloadHash: CatalogFixtures.hashB)
        let refusal = "entry \(policyID) is not its recording's policy ID"
        let version = "entry \(policyID): a policy ID's version is 1"
        await expect(.httpFailure(422, refusal)) { try await upsert(h, publication(policyID, hash: CatalogFixtures.hashB)) }
        func mapped(_ status: Int, _ message: String, listing: String?) -> IrohPublishError {
            IrohPublishError(catalogError: CatalogTagError.httpFailure(status, message),
                             publication: listing.map { CatalogFixtures.publication($0, hash: CatalogFixtures.hashB) })
        }
        // The entry the publish lists: this recording's protected copy is what the node refused.
        XCTAssertEqual(mapped(422, refusal, listing: policyID), .policyIDRefused)
        XCTAssertEqual(mapped(422, version, listing: policyID), .policyIDRefused)
        // The node checks every entry, so it can name another one: the recording published is not at fault.
        let other = CatalogFixtures.otherPolicyID
        XCTAssertEqual(mapped(422, "entry \(other) is not its recording's policy ID", listing: policyID), .otherEntryRefused)
        XCTAssertEqual(mapped(422, "entry \(other): a policy ID's version is 1", listing: policyID), .otherEntryRefused)
        XCTAssertEqual(mapped(422, "entry \(policyID.uppercased()) is not its recording's policy ID", listing: policyID),
                       .otherEntryRefused, "another entry, in uppercase: compared as it is written")
        // A removal lists nothing, so whatever entry the node names is another one.
        XCTAssertEqual(mapped(422, refusal, listing: nil), .otherEntryRefused)
        XCTAssertEqual(mapped(422, version, listing: nil), .otherEntryRefused)
        // Any other refusal, and the same words under another status, stay what they were.
        XCTAssertEqual(mapped(422, "invalid bundle: pointer", listing: policyID), .notAccepted)
        // A payload the node doesn't hold: the listed archive's, another entry's, and any at a removal.
        XCTAssertEqual(mapped(422, "payload \(CatalogFixtures.hashB) is not ingested", listing: policyID), .payloadNotIngested)
        XCTAssertEqual(mapped(422, "payload \(CatalogFixtures.hashC) is not ingested", listing: policyID), .otherEntryRefused)
        XCTAssertEqual(mapped(422, "payload \(CatalogFixtures.hashB) is not ingested", listing: nil), .otherEntryRefused)
        XCTAssertEqual(mapped(404, "payload \(CatalogFixtures.hashB) is not ingested", listing: policyID), .notAccepted)
        XCTAssertEqual(mapped(500, refusal, listing: policyID), .serviceUnreachable)
        XCTAssertEqual(mapped(403, refusal, listing: policyID), .notAccepted)
        XCTAssertEqual(mapped(403, "recording belongs to another account", listing: policyID), .notAccepted,
                       "another account's file is a 403, never a Policy ID refusal")

        // Each is its own case in a log line.
        XCTAssertEqual("\(IrohPublishError.otherEntryRefused)", "otherEntryRefused")
        XCTAssertEqual("\(IrohPublishError.payloadNotIngested)", "payloadNotIngested")
    }

    func testARemovalRefusedForAnotherEntrysPolicyIDBlamesNoRecording() async throws {
        // The catalog lists an entry whose contentID is not its recording's Policy ID as the node reads it. The node
        // checks every entry of the catalog it is sent, so it refuses the removal of another one. This device's manifest
        // of that recording agrees with the entry, so only the node refuses.
        let h = harness()
        try h.manifests.store(CatalogFixtures.otherPolicyManifest, for: CatalogFixtures.hashB)
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-a"),
            try await CatalogFixtures.entry(
                CatalogFixtures.otherPolicyID, hash: CatalogFixtures.hashB, manifest: CatalogFixtures.otherPolicyManifest),
        ]))
        await h.stub.setRecordingPolicyID(policyID, payloadHash: CatalogFixtures.hashB)
        let refusal = "entry \(CatalogFixtures.otherPolicyID) is not its recording's policy ID"

        do {
            try await remove(h, "rec-a")
            XCTFail("the node refuses the catalog")
        } catch {
            XCTAssertEqual(error as? CatalogTagError, .httpFailure(422, refusal))
            XCTAssertEqual(IrohPublishError(catalogError: error), .otherEntryRefused, "as `IrohPublisher.remove` maps it")
        }
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 3, "nothing saved")

        // Removing the refused entry itself leaves a catalog the node takes.
        try await remove(h, CatalogFixtures.otherPolicyID)
        let after = try await h.stub.currentCatalog()?.entries.map(\.contentID)
        XCTAssertEqual(after, ["rec-a"])
    }

    func testAChangedArchiveReplacesItsEarlierEntryInOneSignedUpdate() async throws {
        let h = harness()
        try await seed(h, seq: 4, listing: ["rec-a", "rec-b"])

        let listing = try await h.service.upsert(publication(
            policyID, hash: CatalogFixtures.hashB, replacing: ["rec-a", "rec-gone", policyID, "rec-a"]))

        XCTAssertEqual(listing, CatalogListingResult(contentID: policyID, replaced: ["rec-a"]),
                       "only what the base lists, once, and never the publication itself")
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed.map { Set($0) }, [["rec-b", policyID]], "added and dropped in the one document")
        let puts = await nodePuts(h)
        XCTAssertEqual(puts, 1, "one upload")
        XCTAssertEqual(h.fake.prompts.count, 1, "one prompt")
        let body = try unwrapped(try await v2Puts(h).last?.putBody())
        XCTAssertEqual(Set(body.indexContentIDs), ["rec-b", policyID], "the node's index drops it too")

        // An earlier archive's Policy ID is replaced the same way.
        let again = harness()
        try await seed(again, seq: 1, listing: [CatalogFixtures.otherPolicyID, "rec-b"])
        let second = try await again.service.upsert(publication(
            policyID, hash: CatalogFixtures.hashB, replacing: ["rec-a", CatalogFixtures.otherPolicyID]))
        XCTAssertEqual(second?.replaced, [CatalogFixtures.otherPolicyID])
        let relisted = try await putContentIDs(again)
        XCTAssertEqual(relisted.map { Set($0) }, [["rec-b", policyID]])

        // A publication under a file-name id replaces too.
        let named = harness()
        try await seed(named, seq: 1, listing: ["rec-a", "rec-b"])
        let third = try await named.service.upsert(publication("rec-c", hash: CatalogFixtures.hashB, replacing: ["rec-a"]))
        XCTAssertEqual(third, CatalogListingResult(contentID: "rec-c", replaced: ["rec-a"]))
    }

    func testAReplaceInAFullCatalogIsNotGrowth() async throws {
        var entries: [ArkavoCatalog.CreatorCatalog.Entry] = []
        for index in 0..<ArkavoCatalog.CreatorCatalog.maxEntries {
            entries.append(ArkavoCatalog.CreatorCatalog.Entry(
                contentID: "rec-\(index)", version: 1, payloadHash: CatalogFixtures.hashC, payloadSize: 10, metadata: Data([1])))
        }
        let full = try await CatalogFixtures.envelope(entries)

        // Nothing replaced, or a candidate the catalog doesn't list: full.
        for replacing in [[], ["rec-unlisted"]] {
            let h = harness()
            await h.stub.setPointer(seq: 1, envelope: full)
            await expect(.catalogFull) {
                try await upsert(h, publication(policyID, hash: CatalogFixtures.hashB, replacing: replacing))
            }
            XCTAssertTrue(h.sealer.seals.isEmpty)
            await assertNothingSigned(h)
        }

        // One entry replaced: the catalog still lists the limit, so the limit doesn't refuse it. The full catalog's
        // entries are stand-ins, which the check refuses, so the update doesn't go on to the PUT here. A replace that
        // reaches the node is `testAChangedArchiveReplacesItsEarlierEntryInOneSignedUpdate`.
        let h = harness()
        await h.stub.setPointer(seq: 1, envelope: full)
        do {
            try await upsert(h, publication(policyID, hash: CatalogFixtures.hashB, replacing: ["rec-7"]))
            XCTFail("the fixture's stand-in entries don't pass the check")
        } catch {
            XCTAssertNotEqual(error as? CatalogTagError, .catalogFull, "past the limit, and on to the check")
        }
        XCTAssertFalse(h.sealer.seals.isEmpty, "the publication's metadata was sealed: it is past the limit")
    }

    func testReplacingAMarkedEntryIsItsUpdate() async throws {
        // Replacing only the unmarked entry clears nothing, so the update is still refused.
        let blocked = try await markedCatalog()
        await expect(.obsoleteCryptoListed(count: 1), "replacing an unmarked entry") {
            try await upsert(blocked, publication(policyID, hash: CatalogFixtures.hashB, replacing: ["rec-a"]))
        }
        await assertNothingSigned(blocked)

        // Replacing the marked entry is how a re-protected recording clears it.
        let h = try await markedCatalog()
        let listing = try await h.service.upsert(publication(policyID, hash: CatalogFixtures.hashB, replacing: ["rec-old"]))
        XCTAssertEqual(listing, CatalogListingResult(contentID: policyID, replaced: ["rec-old"]))
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed.map { Set($0) }, [["rec-a", policyID]])
        let after = try await h.service.readLiveCatalog()
        XCTAssertEqual(after.entries.map(\.conditions), [[], []], "nothing is marked any more")
    }

    func testAReRunResolvesTheListingAgain() async throws {
        // Prepared to replace rec-a; another device removes rec-a and lists rec-x before the commit.
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication(policyID, hash: CatalogFixtures.hashB, replacing: ["rec-a"])))
        XCTAssertEqual(prepared.listing, CatalogListingResult(contentID: policyID, replaced: ["rec-a"]))
        try await seed(h, seq: 4, listing: ["rec-x"])
        try await commit(h, prepared)
        XCTAssertEqual(prepared.listing, CatalogListingResult(contentID: policyID, replaced: ["rec-a"]),
                       "the re-run drops nothing, and the update still reports the entry it set out to replace, now gone")
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed.map { Set($0) }, [["rec-x", policyID]])

        // Another device saved the earlier entry again before the commit: the re-run drops it, and reports it once.
        let kept = harness()
        try await seed(kept, seq: 3, listing: ["rec-a", "rec-c"])
        let again = try await prepare(kept, .list(publication(policyID, hash: CatalogFixtures.hashB, replacing: ["rec-a", "rec-c"])))
        XCTAssertEqual(again.listing?.replaced, ["rec-a", "rec-c"])
        try await seed(kept, seq: 4, listing: ["rec-c", "rec-x"])
        try await commit(kept, again)
        XCTAssertEqual(again.listing, CatalogListingResult(contentID: policyID, replaced: ["rec-c", "rec-a"]),
                       "what the re-run dropped, then what the first prepare dropped and the catalog no longer lists")

        // Prepared as a fresh entry; another device lists the same TDF under the file-name id before the commit.
        let same = harness()
        try await seed(same, seq: 3, listing: ["rec-b"], hashes: [CatalogFixtures.hashC])
        let update = try await prepare(same, .list(publication(policyID, hash: CatalogFixtures.hashB, replacing: ["rec-a"])))
        XCTAssertEqual(update.listing?.contentID, policyID)
        try await seed(same, seq: 4, listing: ["rec-b", "rec-a"], hashes: [CatalogFixtures.hashC, CatalogFixtures.hashB])
        try await commit(same, update)
        XCTAssertEqual(update.listing, CatalogListingResult(contentID: "rec-a"), "the entry that already lists the TDF")
        let puts = await nodePuts(same)
        XCTAssertEqual(puts, 0, "nothing saved: the catalog already lists it")
    }

    func testARetryAfterALostAnswerStillReportsTheReplace() async throws {
        // The node saves the update that replaces rec-a, and its answer never arrives.
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a", "rec-b"])
        let prepared = try await prepare(h, .list(publication(policyID, hash: CatalogFixtures.hashB, replacing: ["rec-a"])))
        XCTAssertFalse(prepared.isAlreadyListed)
        await h.stub.loseNextV2PutResponse()
        await expect(.outcomeUnknown, "the answer was lost") { try await commit(h, prepared) }
        let saved = try unwrapped(try await h.stub.currentCatalog())
        XCTAssertEqual(Set(saved.entries.map(\.contentID)), ["rec-b", policyID], "the node holds the update")
        XCTAssertFalse(prepared.isSpent, "kept for a retry")

        // The retry meets a catalog that already lists the entry: nothing more is saved, and the replace is reported.
        try await commit(h, prepared)

        XCTAssertEqual(prepared.listing, CatalogListingResult(contentID: policyID, replaced: ["rec-a"]))
        XCTAssertTrue(prepared.isAlreadyListed)
        let puts = await nodePuts(h)
        XCTAssertEqual(puts, 1, "the one PUT the node saved")
        XCTAssertEqual(h.fake.prompts.count, 1, "the retry signs nothing")
    }

    // MARK: - Obsolete crypto

    func testAnRSAArchiveIsNeverListed() async throws {
        let h = harness()
        await expect(.obsoleteArchive) {
            try await upsert(h, publication("rec-a", manifest: CatalogFixtures.rsaRecordingManifest))
        }
        await assertNothingSigned(h)
        let puts = await nodePuts(h)
        XCTAssertEqual(puts, 0)

        // The same payload already listed is refused too, and its RSA manifest is not kept.
        let listed = harness()
        try await seed(listed, seq: 1, listing: ["rec-a"])
        await expect(.obsoleteArchive, "the listed payload") {
            try await upsert(listed, publication("rec-a", manifest: CatalogFixtures.rsaRecordingManifest))
        }
        await assertNothingSigned(listed)
        XCTAssertEqual(listed.manifests.manifest(payloadHash: CatalogFixtures.hashA), CatalogFixtures.recordingManifest,
                       "the kept manifest is left as it was")
    }

    func testARecordingThatWasNotPackagedIsNeverListed() async throws {
        let alone = CatalogFixtures.policyOfBodyAlone
        let manifest = CatalogFixtures.unpackagedManifest(alone)
        // Members of another kind don't count, however many, and one the packaging adds does.
        for (members, isPackaged) in [("", false), (#""v":1,"#, false), (#""arkavo":1,"arkavo_components":[],"x:arkavo:y":1,"#, false),
                                      (#""arkavo:components":[],"#, true)] {
            let policy = Data("{\(members)".utf8) + alone.dropFirst()
            XCTAssertEqual(PolicyAttributes.isOfPackagedRecording(manifestJSON: CatalogFixtures.unpackagedManifest(policy)),
                           isPackaged, members)
        }
        for id in [policyID, "rec-a"] {
            let h = harness()
            await expect(.recordingNotPackaged, id) { try await upsert(h, publication(id, manifest: manifest)) }
            await assertNothingSigned(h)
            let puts = await nodePuts(h)
            XCTAssertEqual(puts, 0)
        }
        // The payload already listed is refused too, and the kept manifest is left as it was.
        let listed = harness()
        try await seed(listed, seq: 1, listing: ["rec-a"])
        await expect(.recordingNotPackaged, "the listed payload") {
            try await upsert(listed, publication("rec-a", manifest: manifest))
        }
        await assertNothingSigned(listed)
        XCTAssertEqual(listed.manifests.manifest(payloadHash: CatalogFixtures.hashA), CatalogFixtures.recordingManifest)
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.recordingNotPackaged), .recordingNotPackaged)
    }

    func testMarkedCatalogBlocksANewPublishButAllowsRemovalAndUpdate() async throws {
        let h = try await markedCatalog()

        await expect(.obsoleteCryptoListed(count: 1), "a new entry") { try await upsert(h, publication("rec-b")) }
        await expect(.obsoleteCryptoListed(count: 1), "an update of an unmarked entry") {
            try await upsert(h, publication("rec-a", hash: CatalogFixtures.hashB))
        }
        await assertNothingSigned(h)

        let unmarked = try await markedCatalog()
        try await remove(unmarked, "rec-a")
        let withoutUnmarked = try await putContentIDs(unmarked)
        XCTAssertEqual(withoutUnmarked, [["rec-old"]], "a removal of an unmarked entry goes through")

        let marked = try await markedCatalog()
        try await remove(marked, "rec-old")
        let withoutMarked = try await putContentIDs(marked)
        XCTAssertEqual(withoutMarked, [["rec-a"]], "a removal of the marked entry goes through")

        let all = try await markedCatalog()
        let removed = try await all.service.removeAll()
        XCTAssertTrue(removed)
        let emptied = try await putContentIDs(all)
        XCTAssertEqual(emptied, [[]], "removing every entry goes through")

        try await upsert(h, publication("rec-old", hash: CatalogFixtures.hashB))
        let updated = try await putContentIDs(h)
        XCTAssertEqual(updated.map { Set($0) }, [["rec-old", "rec-a"]], "an update of the marked entry goes through")

        // ML-KEM metadata over a payload whose kept manifest is RSA-wrapped is marked too.
        let payload = harness()
        try payload.manifests.store(CatalogFixtures.rsaRecordingManifest, for: CatalogFixtures.hashC)
        await payload.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-rsa", hash: CatalogFixtures.hashC),
        ]))
        await expect(.obsoleteCryptoListed(count: 1), "an RSA payload") { try await upsert(payload, publication("rec-b")) }
        await assertNothingSigned(payload, "an RSA payload")
    }

    func testTheUpdateOfAnEntryMarkedOnlyByItsPayloadGoesThroughWhileAnotherIsMarked() async throws {
        // rec-rsa's metadata is ML-KEM; only the kept manifest of the payload it lists (hashC) is RSA-wrapped. rec-old's
        // metadata is RSA. The update replaces rec-rsa's payload, so the check reads the replaced payload's kept copy.
        let h = harness()
        try h.manifests.store(CatalogFixtures.rsaRecordingManifest, for: CatalogFixtures.hashC)
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-rsa", hash: CatalogFixtures.hashC),
            try await CatalogFixtures.entry("rec-old", legacyRSAMetadata: true),
        ]))

        try await upsert(h, publication("rec-rsa", hash: CatalogFixtures.hashB))

        let updated = try await putContentIDs(h)
        XCTAssertEqual(updated.map { Set($0) }, [["rec-rsa", "rec-old"]])
    }

    func testTheGateJudgesTheManifestTheCheckRecoveredEvenWhenItCannotBeKept() async throws {
        // A store that can't write: a manifest recovered from an archive is checked but not kept.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("NotADirectory-\(UUID().uuidString)")
        try Data().write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let unkept = String(repeating: "68", count: 32)
        let archives = FakeArchives(["rec-rsa": (unkept, CatalogFixtures.rsaRecordingManifest)])
        let h = harness(archives: archives, manifests: CatalogManifestDirectory(directory: file))
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-rsa", hash: unkept),
        ]))

        await expect(.obsoleteCryptoListed(count: 1)) { try await upsert(h, publication("rec-b")) }

        XCTAssertEqual(archives.lookups, ["rec-rsa"], "recovered once, by the check")
        XCTAssertNil(h.manifests.manifest(payloadHash: unkept), "the store kept nothing")
        await assertNothingSigned(h)
    }

    func testUpdateClearsTheMarkOnTheNextRead() async throws {
        let h = try await markedCatalog()
        let before = try await h.service.readLiveCatalog()
        XCTAssertEqual(before.entries.first { $0.contentID == "rec-old" }?.conditions, [.obsoleteCrypto])
        // A payload hash the seeded store doesn't hold, so only the update can keep its manifest.
        let fresh = String(repeating: "72", count: 32)
        XCTAssertNil(h.manifests.manifest(payloadHash: fresh))

        try await upsert(h, publication("rec-old", hash: fresh))

        XCTAssertEqual(h.manifests.manifest(payloadHash: fresh), CatalogFixtures.recordingManifest,
                       "the update keeps its archive's manifest")
        let after = try await h.service.readLiveCatalog()
        XCTAssertEqual(Set(after.entries.map(\.contentID)), ["rec-old", "rec-a"])
        XCTAssertEqual(after.entries.map(\.conditions), [[], []], "the update's ML-KEM metadata and payload clear the mark")
    }

    func testAReRunOntoACatalogListingAnRSAPayloadIsRefusedAndKeepsTheUpdate() async throws {
        let rsaEntry = try await CatalogFixtures.entry("rec-rsa", hash: CatalogFixtures.hashC)
        let marked = try await CatalogFixtures.envelope([try await CatalogFixtures.entry("rec-a"), rsaEntry])

        // Another device lists rec-rsa, whose payload's kept manifest is RSA-wrapped, between the prepare and the
        // commit.
        let h = harness()
        try h.manifests.store(CatalogFixtures.rsaRecordingManifest, for: CatalogFixtures.hashC)
        try await seed(h, seq: 3, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication("rec-b")))
        await h.stub.setPointer(seq: 4, envelope: marked)

        await expect(.obsoleteCryptoListed(count: 1), "moved") { try await commit(h, prepared) }
        let puts = await v2Puts(h).count
        XCTAssertEqual(puts, 0, "the stale bundle never went, and the re-run sent nothing")
        XCTAssertEqual(h.fake.prompts.count, 1, "no second prompt for a refused re-run")
        XCTAssertFalse(prepared.isSpent, "the prepared update is kept")

        // The same catalog wins a race: the prepared bundle's PUT gets a 409, and the re-run is refused.
        let race = harness()
        try race.manifests.store(CatalogFixtures.rsaRecordingManifest, for: CatalogFixtures.hashC)
        try await seed(race, seq: 3, listing: ["rec-a"])
        let raced = try await prepare(race, .list(publication("rec-b")))
        await race.stub.raceNextV2Put(seq: 4, envelope: marked)

        await expect(.obsoleteCryptoListed(count: 1), "409") { try await commit(race, raced) }
        let racePuts = await v2Puts(race).count
        XCTAssertEqual(racePuts, 1, "only the PUT that lost the race; no second")
        let stored = await race.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 4, "the winner's pointer stays")
        XCTAssertEqual(race.fake.prompts.count, 1, "no second prompt for a refused re-run")
        XCTAssertFalse(raced.isSpent, "the prepared update is kept")
    }

    func testMissingManifestComesBeforeTheGate() async throws {
        let h = harness()
        // The harness keeps a manifest under every fixture hash, so the unkept payload has a hash of its own.
        let unkept = String(repeating: "99", count: 32)
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-old", hash: unkept, legacyRSAMetadata: true),
        ]))

        await expect(.missingManifest(contentID: "rec-old", title: "Studio session")) {
            try await upsert(h, publication("rec-b"))
        }
        await assertNothingSigned(h)
    }

    func testObsoleteRefusalsMapToTheirOwnErrors() {
        let listed = IrohPublishError(catalogError: CatalogTagError.obsoleteCryptoListed(count: 2))
        XCTAssertEqual(listed, .obsoleteCryptoListed(count: 2))
        let archive = IrohPublishError(catalogError: CatalogTagError.obsoleteArchive)
        XCTAssertEqual(archive, .obsoleteEncryption)
    }
}

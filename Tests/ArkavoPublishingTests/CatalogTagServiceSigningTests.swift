import ArkavoCatalog
import OpenTDFKit
import XCTest
@testable import ArkavoPublishing

/// What a prepare signs and a commit sends: the device token, the seq, conflicts and moved bases; and the live read, which
/// signs nothing.
final class CatalogTagServiceSigningTests: CatalogTagServiceTestCase {
    // MARK: - The device token

    /// Every request that is not a PUT is a read, which carries no device token.
    private func assertReadsCarryNoDeviceToken(_ h: Harness, file: StaticString = #filePath, line: UInt = #line) async {
        for request in await h.stub.requests where request.method != "PUT" {
            XCTAssertNil(request.headers["X-Entity-Token"], request.line, file: file, line: line)
        }
    }

    func testEveryV2PutCarriesTheDeviceTokenForItsOwnPasskeyToken() async throws {
        let h = harness(deviceToken: "device-token-1")
        try await upsert(h, publication("rec-a"))
        try await remove(h, "rec-a")

        let puts = await v2Puts(h)
        XCTAssertEqual(puts.count, 2, "a publish and a removal")
        for put in puts {
            XCTAssertEqual(put.headers["X-Entity-Token"], "device-token-1")
            XCTAssertEqual(put.headers["Authorization"], "Bearer \(Self.validToken)")
        }
        XCTAssertEqual(h.deviceToken.calls, [Self.validToken, Self.validToken], "once per PUT, for the token it sends")
        await assertReadsCarryNoDeviceToken(h)
    }

    func testTheDeviceTokenAskedForIsTheOneTheCommitSends() async throws {
        let h = harness(deviceToken: "device-token-1")
        let prepared = try await prepare(h, .list(publication("rec-a")))
        let signedIn = TestTokens.token(sub: sub, exp: 1_792_371_723 + 7200)
        h.credentials.token = signedIn
        try await commit(h, prepared)

        let puts = await v2Puts(h)
        XCTAssertEqual(puts.map { $0.headers["Authorization"] }, ["Bearer \(signedIn)"])
        XCTAssertEqual(puts.map { $0.headers["X-Entity-Token"] }, ["device-token-1"])
        XCTAssertEqual(h.deviceToken.calls, [signedIn])
    }

    func testWithoutADeviceTokenTheV2PutHasNoHeaderAndStillSaves() async throws {
        for (label, answer) in [("none", nil), ("empty", "")] as [(String, String?)] {
            let h = harness(deviceToken: answer)
            try await upsert(h, publication("rec-a"))
            let puts = await v2Puts(h)
            XCTAssertEqual(puts.count, 1, label)
            XCTAssertNil(puts.first?.headers["X-Entity-Token"], label)
            XCTAssertEqual(puts.first?.headers["Authorization"], "Bearer \(Self.validToken)", label)
            XCTAssertEqual(h.deviceToken.calls, [Self.validToken], label)
        }
    }

    // MARK: - Signing

    func testSeqIsOneMoreThanTheHigherOfStoredAndThisDevices() async throws {
        let other = TestTokens.owner
        let cases: [(stored: UInt64, local: [(account: String, seq: UInt64)], expected: UInt64)] = [
            (7, [(sub, 9)], 10),
            (12, [(sub, 9)], 13),
            (7, [(other, 50)], 8),
        ]
        for check in cases {
            let context = "stored \(check.stored), local \(check.local)"
            let h = harness()
            try await seed(h, seq: check.stored, listing: ["rec-a"])
            for record in check.local { h.seqs.record(sub: record.account, seq: record.seq) }

            try await upsert(h, publication("rec-b"))
            let signed = await h.stub.v2Pointer?.seq
            XCTAssertEqual(signed, check.expected, context)
            XCTAssertEqual(h.seqs.highest(sub: sub), check.expected, context)
            if check.local.contains(where: { $0.account == other }) {
                XCTAssertEqual(h.seqs.highest(sub: other), 50, "another account's record is left alone")
            }
        }

        // No seq is left above the contract's maximum: nothing is signed.
        let h = harness()
        h.seqs.record(sub: sub, seq: CatalogPointer.maxSeq)
        await expect(.catalogUnreadable, "maximum seq") { try await upsert(h, publication("rec-a")) }
        await assertNothingSigned(h, "maximum seq")
    }

    func testSeqIsRecordedOnceAnAssertionExists() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        await h.stub.failV2Puts(status: 422, error: "invalid catalog: x", times: 1)

        await expect(.httpFailure(422, "invalid catalog: x")) { try await upsert(h, publication("rec-b")) }
        XCTAssertEqual(h.seqs.highest(sub: sub), 4, "the signed seq is used even though the PUT failed")
        let storedAfterFailure = await h.stub.v2Pointer?.seq
        XCTAssertEqual(storedAfterFailure, 3)

        try await upsert(h, publication("rec-b"))
        let stored = try unwrapped(await h.stub.v2Pointer)
        XCTAssertEqual(stored.seq, 5, "stored + 2: the failed PUT's seq is not signed again")
        XCTAssertEqual(h.seqs.highest(sub: sub), 5)
        XCTAssertEqual(h.fake.prompts.count, 2)
        XCTAssertEqual(h.fake.prompts.last?.challenge, CatalogSigner.challenge(for: stored.bytes))
    }

    func testCancelledSigningUpdatesNothing() async throws {
        let outcomes: [(FakePasskey.Behavior, CatalogTagError)] = [
            (.cancel, .signingCancelled),
            (.fail, .signingFailed),
            (.userID(Data(repeating: 9, count: 16)), .wrongPasskey),
        ]
        for (behavior, expected) in outcomes {
            let context = "\(expected)"
            let h = harness()
            h.fake.behavior = behavior
            await expect(expected, context) { try await upsert(h, publication("rec-a")) }

            XCTAssertEqual(h.fake.prompts.count, 1, context)
            let identityLines = await h.identity.requests.map(\.line)
            XCTAssertEqual(identityLines, ["GET /authenticate"], "\(context): no attestation request")
            let puts = await nodePuts(h)
            XCTAssertEqual(puts, 0, context)
            XCTAssertNil(h.seqs.highest(sub: sub), "\(context): no seq used")
            XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing], context)
        }
    }

    func testAPublishAfterANodeRefusalAsksForItsOwnAttestation() async throws {
        let unknownKey = "invalid bundle: credential signed by an unknown key"
        let issuerMismatch = "invalid bundle: credential issuer mismatch"
        let idMismatch = "invalid bundle: assertion credentialId does not match the attested credential"
        let otherBundle = "invalid bundle: catalogHash or catalogSize does not match the document"
        let refusals: [(status: Int, error: String, thrown: CatalogTagError)] = [
            (403, "passkey credential unknown", .passkeyRefused),
            (403, "passkey credential revoked", .passkeyRefused),
            (403, "passkey credential belongs to another subject", .passkeyRefused),
            (422, unknownKey, .httpFailure(422, unknownKey)),
            (422, issuerMismatch, .httpFailure(422, issuerMismatch)),
            (422, idMismatch, .httpFailure(422, idMismatch)),
            (403, "publishing entitlement required", .httpFailure(403, "publishing entitlement required")),
            (422, otherBundle, .httpFailure(422, otherBundle)),
            (502, "key set unavailable", .httpFailure(502, "key set unavailable")),
            (502, "credential status unavailable", .httpFailure(502, "credential status unavailable")),
        ]
        let signature = ["GET /authenticate", "POST /passkeys/credential-attestation"]
        for refusal in refusals {
            let context = "\(refusal.status) \(refusal.error)"
            let h = harness()
            await h.stub.failV2Puts(status: refusal.status, error: refusal.error, times: 1)

            await expect(refusal.thrown, context) { try await upsert(h, publication("rec-a")) }
            let puts = await v2Puts(h).count
            XCTAssertEqual(puts, 1, "\(context): not re-run")
            XCTAssertEqual(h.fake.prompts.count, 1, context)
            let firstLines = await h.identity.requests.map(\.line)
            XCTAssertEqual(firstLines, signature, context)

            // The next publish signs again, and asks the identity service for the attestation of that signature.
            try await upsert(h, publication("rec-a"))
            let lines = await h.identity.requests.map(\.line)
            XCTAssertEqual(lines, signature + signature, context)
            XCTAssertEqual(h.fake.prompts.count, 2, context)
            let published = await v2Puts(h).count
            XCTAssertEqual(published, 2, context)
        }
    }

    func testACatalogIsPublishedAndReadBackWhateverTheSizeOfItsAttestation() async throws {
        // The fixture attestation is signed with ES256, and the stub node verifies its bundle. One signed with ML-DSA-87
        // is larger than 4,096 bytes (the signature alone is 4,627), and 16,384 is the most a bundle takes. The service
        // does not parse an attestation and the stub's verifier knows only the fixture, so for those the stub checks the
        // pointer alone.
        let fixture = Data(hex: CatalogSigningFixtures.attestationHex)
        let cases: [(name: String, attestation: Data)] = [
            ("ES256", fixture),
            ("ML-DSA-87", Data(repeating: 0xA5, count: 5_007)),
            ("the largest", Data(repeating: 0x5A, count: 16_384)),
        ]
        for test in cases {
            let h = harness()
            if test.attestation != fixture { await h.stub.setVerifiesBundles(false) }
            await h.identity.setAttestation(200, #"{"attestation":"\#(Base64URL.encode(test.attestation))"}"#)

            try await upsert(h, publication("rec-a"))
            let first = try unwrapped(await v2Puts(h).last, test.name)
            XCTAssertEqual(try first.putBody().bundle.attestation, test.attestation, "\(test.name): sent as received")
            let firstBody = try unwrapped(first.body, test.name)
            XCTAssertLessThanOrEqual(firstBody.count, CatalogPublishRequest.maxBytes, test.name)

            // The node serves that bundle from here on: the next publish reads its pointer and merges on it.
            try await upsert(h, publication("rec-b"))
            let puts = await v2Puts(h)
            XCTAssertEqual(puts.map { $0.headers["If-Match"] }, [nil, #""1""#], "\(test.name): merged on the stored pointer")
            let second = try unwrapped(puts.last, test.name)
            XCTAssertEqual(try second.putBody().bundle.attestation, test.attestation, test.name)
            let entries = try await second.sentCatalog().entries.map(\.contentID)
            XCTAssertEqual(entries, ["rec-a", "rec-b"], test.name)
            let stored = try unwrapped(await h.stub.v2Pointer, test.name)
            XCTAssertEqual(stored.seq, 2, test.name)
            let prompts = h.fake.prompts.count
            XCTAssertEqual(prompts, 2, "\(test.name): one signature for each publish")
        }
    }

    func testPhasesAreReadingThenSigningThenSaving() async throws {
        let h = harness()
        try await upsert(h, publication("rec-a"))
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving])

        // A removal signs and saves the same way.
        try await upsert(h, publication("rec-b"))
        try await remove(h, "rec-a")
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving,
                                         .readingCatalog, .signing, .saving,
                                         .readingCatalog, .signing, .saving])
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed.last, ["rec-b"])
        let seq = await h.stub.v2Pointer?.seq
        XCTAssertEqual(seq, 3)
    }

    func testMissingTokenOrSubThrowsBeforeAnyRequest() async {
        let cases: [(token: String?, subject: String?)] = [(nil, sub), (Self.validToken, nil)]
        for check in cases {
            let context = check.token == nil ? "no token" : "no sub"
            let h = harness(token: check.token, subject: check.subject)
            await expect(.notAuthenticated, context) { try await upsert(h, publication("rec-a")) }
            let requests = await h.stub.requests.count
            XCTAssertEqual(requests, 0, "\(context): no request")
            XCTAssertTrue(h.phases.phases.isEmpty, "\(context): no phase")
            await assertNothingSigned(h, context)
        }
    }

    func testIssuedAtIsTheClockWhenThePointerIsBuilt() async throws {
        // The first read checks the token; the pointer is built from a later read, a minute on, not from publishedAt.
        let clock = SteppingClock(first: Self.now, later: Self.now.addingTimeInterval(60))
        let h = harness(clock: { clock.read() })
        try await upsert(h, publication("rec-a"))
        let issuedAt = await h.stub.v2Pointer?.issuedAt
        XCTAssertEqual(issuedAt, Self.now.addingTimeInterval(60))
    }

    func testSeqStaysUsedWhenTheAttestationFails() async throws {
        let h = harness()
        await h.identity.setAttestation(500, #"{"error":"server_error","error_description":"x"}"#)
        await expect(.identityUnavailable) { try await upsert(h, publication("rec-a")) }

        XCTAssertEqual(h.fake.prompts.count, 1)
        XCTAssertEqual(h.seqs.highest(sub: sub), 1, "the prompt signed seq 1, so it is used")
        let identityLines = await h.identity.requests.map(\.line)
        XCTAssertEqual(identityLines, ["GET /authenticate", "POST /passkeys/credential-attestation"])
        let puts = await nodePuts(h)
        XCTAssertEqual(puts, 0)
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing])

        // The next publish signs above it.
        await h.identity.setAttestation(200, #"{"attestation":"\#(CatalogSigningFixtures.attestation)"}"#)
        try await upsert(h, publication("rec-a"))
        let seq = await h.stub.v2Pointer?.seq
        XCTAssertEqual(seq, 2)
    }

    func testConcurrentUpsertsSerialize() async throws {
        let h = harness()
        let probe = UpsertProbe()
        // Each prompt stays open until both upserts have been called, then a while longer: the other publish must
        // wait.
        h.fake.whileOpen = {
            var turns = 0
            while probe.started < 2, turns < 1000 {
                await Task.yield()
                turns += 1
            }
            probe.startedAtPrompts.append(probe.started)
            for _ in 0 ..< 50 { await Task.yield() }
        }
        let service = h.service
        let publications = [publication("rec-a"), publication("rec-b")]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for publication in publications {
                group.addTask {
                    await probe.markStarted()
                    try await service.upsert(publication)
                }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(h.fake.prompts.count, 2)
        XCTAssertEqual(probe.startedAtPrompts.first, 2, "the second upsert was called while the first prompt was open")
        // The cycles never overlap: the first one's PUT is sent before the second one reads the pointer.
        let lines = await h.stub.requests.map {
            $0.path.hasPrefix("/catalog-documents/") ? "GET /catalog-documents" : $0.line
        }
        XCTAssertEqual(lines, [
            "GET /v2/catalogs/\(sub)",
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
            "GET /v2/catalogs/\(sub)",
            "GET /catalog-documents",
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ])
        let listed = try await putContentIDs(h)
        XCTAssertEqual(Set(try XCTUnwrap(listed.last)), ["rec-a", "rec-b"])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 2)
    }

    // MARK: - Conflicts

    func testConflictReReadsReMergesAndSignsAgainOnce() async throws {
        let h = harness()
        let first = try await seed(h, seq: 3, listing: ["rec-a"])
        let winner = try await CatalogFixtures.envelope(listing: ["rec-a", "rec-x"])
        await h.stub.raceNextV2Put(seq: 4, envelope: winner)
        try await upsert(h, publication("rec-b"))

        let requests = await h.stub.requests
        XCTAssertEqual(requests.map(\.line), [
            "GET /v2/catalogs/\(sub)",
            documentLine(first),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
            "GET /v2/catalogs/\(sub)",
            documentLine(winner),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ])
        let reads = requests.filter { $0.line == "GET /v2/catalogs/\(sub)" }
        XCTAssertEqual(reads.map(\.cachePolicy), Array(repeating: .reloadIgnoringLocalCacheData, count: 4))
        XCTAssertEqual(h.sealer.opens.map(\.ztdf), [first, winner], "the winner's envelope is opened for the re-merge")

        // The second PUT carries the re-merged catalog, re-sealed, not the first one under a higher seq.
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed, [["rec-a", "rec-b"], ["rec-a", "rec-b", "rec-x"]])
        XCTAssertEqual(h.sealer.envelopeSeals.count, 2)
        let stored = try unwrapped(await h.stub.v2Pointer)
        XCTAssertEqual(stored.seq, 5)
        XCTAssertEqual(h.fake.prompts.last?.challenge, CatalogSigner.challenge(for: stored.bytes))
        let identityLines = await h.identity.requests.map(\.line)
        XCTAssertEqual(
            identityLines, ["GET /authenticate", "POST /passkeys/credential-attestation",
                            "GET /authenticate", "POST /passkeys/credential-attestation"],
            "the second signature asks for its own attestation")
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving, .signing, .saving])
        XCTAssertEqual(h.seqs.highest(sub: sub), 5)
    }

    func testRetryAfterConflictRebuildsMetadataWithTheFreshVersion() async throws {
        let h = harness()
        let listed = try await CatalogFixtures.entry("rec-a", version: 1, hash: CatalogFixtures.hashA)
        await h.stub.setPointer(seq: 3, envelope: try await CatalogFixtures.envelope([listed]))
        // Another device republishes rec-a at version 3 just before this device's PUT: the node answers 412.
        let moved = try await CatalogFixtures.entry("rec-a", version: 3, hash: CatalogFixtures.hashC)
        await h.stub.moveBaseBeforeNextV2Put(seq: 4, envelope: try await CatalogFixtures.envelope([moved]))

        try await upsert(h, publication("rec-a", hash: CatalogFixtures.hashB))

        let versions = try h.sealer.metadataSeals.map { try CatalogEntryMetadata.decode($0.plaintext).version }
        XCTAssertEqual(versions, [2, 4], "each attempt seals metadata with the version of its own read")
        var sent: [UInt64] = []
        for put in await v2Puts(h) { sent.append(try unwrapped(try await put.sentCatalog().entry(contentID: "rec-a")).version) }
        XCTAssertEqual(sent, [2, 4])
        let stored = try unwrapped(try await h.stub.currentCatalog()?.entry(contentID: "rec-a"))
        XCTAssertEqual(stored.version, 4)
        XCTAssertEqual(stored.payloadHash, CatalogFixtures.hashB)
        try assertTrue(await CatalogFixtures.metadata(of: stored).isBound(to: stored))
        XCTAssertEqual(h.fake.prompts.count, 2)
    }

    func testThePutNamesThePointerItWasMergedFrom() async throws {
        let h = harness()
        try await seed(h, seq: 9, listing: ["rec-a"])
        try await upsert(h, publication("rec-b"))

        let put = try unwrapped(await v2Puts(h).last)
        XCTAssertEqual(put.headers["If-Match"], #""9""#, "the node's ETag for seq 9")
        XCTAssertNil(put.headers["If-None-Match"])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 10)
    }

    func testABaseMovedAfterTheLastReadIsA412AndReRunsOnce() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        await h.stub.moveBaseBeforeNextV2Put(seq: 4, envelope: try await CatalogFixtures.envelope(listing: ["rec-a", "rec-x"]))
        try await upsert(h, publication("rec-b"))

        let puts = await v2Puts(h)
        XCTAssertEqual(puts.map { $0.headers["If-Match"] }, [#""3""#, #""4""#])
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed, [["rec-a", "rec-b"], ["rec-a", "rec-b", "rec-x"]], "the second PUT carries the re-merge")
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 5)
        XCTAssertEqual(h.fake.prompts.count, 2)
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving, .signing, .saving])
    }

    func testASecond412ThrowsTheConflict() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        await h.stub.failV2Puts(status: 412, error: "catalog changed since it was read", times: 2)

        do {
            try await upsert(h, publication("rec-b"))
            XCTFail("expected the conflict")
        } catch {
            XCTAssertEqual(error as? CatalogTagError, .baseMoved)
            XCTAssertEqual(IrohPublishError(catalogError: error), .catalogConflict)
        }
        let puts = await v2Puts(h).count
        XCTAssertEqual(puts, 2, "no third attempt")
        XCTAssertEqual(h.fake.prompts.count, 2)
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 3)
    }

    func testConflictSignsAboveTheWinnersSeq() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        // The winner jumped ahead of this device's seq 4.
        await h.stub.raceNextV2Put(seq: 7, envelope: try await CatalogFixtures.envelope(listing: ["rec-a", "rec-x"]))
        try await upsert(h, publication("rec-b"))

        let stored = try unwrapped(await h.stub.v2Pointer)
        XCTAssertEqual(stored.seq, 8, "one above the re-read winner's seq")
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed.last, ["rec-a", "rec-b", "rec-x"])
        XCTAssertEqual(h.seqs.highest(sub: sub), 8)
    }

    func testConflictWhoseReMergeIsUnchangedSignsOnce() async throws {
        let h = harness()
        let first = try await seed(h, seq: 3, listing: ["rec-a"])
        // The other publish already lists the same rec-b.
        let winner = try await CatalogFixtures.envelope(listing: ["rec-a", "rec-b"])
        await h.stub.raceNextV2Put(seq: 4, envelope: winner)
        try await upsert(h, publication("rec-b"))

        let lines = await h.stub.requests.map(\.line)
        XCTAssertEqual(lines, [
            "GET /v2/catalogs/\(sub)",
            documentLine(first),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
            "GET /v2/catalogs/\(sub)",
            documentLine(winner),
        ])
        XCTAssertEqual(h.fake.prompts.count, 1, "no second signature")
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 4, "the winner's pointer stands")
    }

    func testSecondConflictFails() async throws {
        let h = harness()
        try await seed(h, seq: 9, listing: ["rec-a"])
        await h.stub.failV2Puts(status: 409, error: "seq must be greater than 9", times: 2)

        await expect(.httpFailure(409, "seq must be greater than 9")) { try await upsert(h, publication("rec-b")) }
        let puts = await v2Puts(h)
        XCTAssertEqual(puts.count, 2, "no third attempt")
        XCTAssertEqual(try puts.map { try $0.putBody().pointer.seq }, [10, 11])
        XCTAssertEqual(h.seqs.highest(sub: sub), 11, "both signed seqs are used")
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving, .signing, .saving])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 9)
    }

    func testOtherFailuresAreNotRetried() async throws {
        let failures: [(status: Int, message: String)] = [
            (400, "invalid request: x"), (503, "storage unavailable"),
            // The node refusing the catalog's recordings or the envelope's rules: not a conflict.
            (422, "recording lacks the catalog attribute"),
        ]
        for failure in failures {
            let context = failure.message
            let h = harness()
            await h.stub.failV2Puts(status: failure.status, error: failure.message, times: 1)
            await expect(.httpFailure(failure.status, failure.message), context) {
                try await upsert(h, publication("rec-a"))
            }
            let puts = await v2Puts(h).count
            XCTAssertEqual(puts, 1, context)
            XCTAssertEqual(h.fake.prompts.count, 1, context)
            let reads = await h.stub.requests.filter { $0.line == "GET /v2/catalogs/\(sub)" }.count
            XCTAssertEqual(reads, 2, "\(context): the merge's read and the one before the PUT, none after it")
            XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving], context)
        }
    }

    // MARK: - Prepare and commit, a publish's two steps

    func testPrepareSignsAndSavesNothing() async throws {
        let h = harness()
        let base = try await seed(h, seq: 3, listing: ["rec-a"])

        let prepared = try await prepare(h, .list(publication("rec-b")))

        let requests = await lines(h)
        XCTAssertEqual(requests, ["GET /v2/catalogs/\(sub)", documentLine(base)])
        XCTAssertEqual(h.fake.prompts.count, 1)
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving], "saving is reported once the bundle is complete")
        XCTAssertEqual(h.seqs.highest(sub: sub), 4, "the signed seq is used")
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 3, "nothing saved")
        XCTAssertEqual(prepared.sub, sub)
        XCTAssertFalse(prepared.isSpent)
    }

    func testCommitOverAnUnmovedBaseSavesThePreparedBundleWithoutAPrompt() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication("rec-b")))
        let sealed = try XCTUnwrap(h.sealer.envelopeSeals.last?.ztdf)
        let before = await h.stub.requests.count

        try await commit(h, prepared)

        let requests = await h.stub.requests.dropFirst(before)
        XCTAssertEqual(requests.map(\.line), ["GET /v2/catalogs/\(sub)", "PUT /v2/catalogs/\(sub)"])
        let read = try XCTUnwrap(requests.first)
        XCTAssertEqual(read.cachePolicy, .reloadIgnoringLocalCacheData, "the base check reads past the cache")
        XCTAssertEqual(try XCTUnwrap(requests.last).putBody().envelope, sealed, "the prepared envelope is the one sent")
        XCTAssertEqual(h.sealer.envelopeSeals.count, 1, "the commit seals nothing")
        XCTAssertEqual(h.fake.prompts.count, 1, "no prompt at the commit")
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving], "the commit reports no phase of its own")
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 4)

        // From no catalog: the base is "no pointer", and the commit finds it unchanged.
        let empty = harness()
        let first = try await prepare(empty, .list(publication("rec-a")))
        try await commit(empty, first)
        let emptyLines = await lines(empty)
        XCTAssertEqual(emptyLines, ["GET /v2/catalogs/\(sub)", "GET /v2/catalogs/\(sub)", "PUT /v2/catalogs/\(sub)"])
        let emptySeq = await empty.stub.v2Pointer?.seq
        XCTAssertEqual(emptySeq, 1)
    }

    func testCommitWithoutAnAudienceRefusesBeforeAnyRequestAndKeepsTheUpdate() async throws {
        // A kept update, a refused (spent) one, and an unchanged one: the audience went after each was prepared.
        for kind in ["signed", "spent", "unchanged"] {
            let h = harness()
            try await seed(h, seq: 1, listing: ["rec-a"])
            let prepared = try await prepare(h, .list(publication(kind == "unchanged" ? "rec-a" : "rec-b")))
            if kind == "spent" {
                await h.stub.failV2Puts(status: 403, error: "passkey credential revoked", times: 1)
                await expect(.passkeyRefused, kind) { try await commit(h, prepared) }
                XCTAssertTrue(prepared.isSpent, kind)
            }
            let before = await h.stub.requests.count
            let prompts = h.fake.prompts.count

            h.credentials.campaign = "12a"
            await expect(.noAudience, "\(kind), not numeric") { try await commit(h, prepared) }

            let after = await h.stub.requests.count
            XCTAssertEqual(after, before, "\(kind): no request, not even the base check's pointer read")
            XCTAssertEqual(h.fake.prompts.count, prompts, "\(kind): no prompt")
            XCTAssertEqual(prepared.isSpent, kind == "spent", "\(kind): the update is kept as it was")

            // The campaign back: the same update commits.
            h.credentials.campaign = CatalogFixtures.campaignID
            try await commit(h, prepared)
            let stored = await h.stub.v2Pointer?.seq
            // Unchanged sends nothing; a kept bundle is seq 2; a refused one used seq 2, so the re-sign is 3.
            XCTAssertEqual(stored, ["signed": 2, "spent": 3, "unchanged": 1][kind], kind)
        }
    }

    func testAListingSealedForAnotherAudienceIsNeverSentAsItIs() async throws {
        // Prepared with the campaign; at the commit the token names none, so the account's audience is its own.
        let h = harness()
        try await seed(h, seq: 1, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication("rec-b", hash: CatalogFixtures.hashB)))
        let prompts = h.fake.prompts.count
        h.credentials.campaign = nil

        // It is prepared again for the audience of now, and the check refuses the campaign's recordings: no PUT.
        await expect(.recordingLacksCreatorAttribute(title: "Studio session", listed: true)) { try await commit(h, prepared) }
        let puts = await nodePuts(h)
        XCTAssertEqual(puts, 0, "the envelope sealed for the campaign is not sent")
        XCTAssertEqual(h.fake.prompts.count, prompts, "refused before any new prompt")
        XCTAssertFalse(prepared.isSpent)

        // The campaign back: the kept update is the audience's again, and it commits without a new signature.
        h.credentials.campaign = CatalogFixtures.campaignID
        try await commit(h, prepared)
        XCTAssertEqual(h.fake.prompts.count, prompts)
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 2)
    }

    func testCommitWithAnExpiredTokenKeepsTheUpdateForAFreshToken() async throws {
        let h = harness()
        let prepared = try await prepare(h, .list(publication("rec-a")))
        let before = await h.stub.requests.count

        // The token expired during the upload.
        h.credentials.token = TestTokens.token(sub: sub, exp: 1_792_371_723)
        await expect(.tokenExpired) { try await commit(h, prepared) }
        // Another account signed in meanwhile.
        h.credentials.token = Self.validToken
        h.credentials.sub = TestTokens.owner
        await expect(.notAuthenticated) { try await commit(h, prepared) }
        let after = await h.stub.requests.count
        XCTAssertEqual(after, before, "neither sends a request")
        XCTAssertFalse(prepared.isSpent, "nor spends the update")

        // Signed in again: the same bundle goes, with the fresh token and no prompt.
        let fresh = TestTokens.token(sub: sub, exp: 1_792_371_723 + 7200)
        h.credentials.sub = sub
        h.credentials.token = fresh
        try await commit(h, prepared)
        let puts = await v2Puts(h)
        XCTAssertEqual(puts.count, 1)
        XCTAssertEqual(puts.first?.headers["Authorization"], "Bearer \(fresh)")
        XCTAssertEqual(h.fake.prompts.count, 1)
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 1)
    }

    func testTwoPreparesOnOneDeviceKeepBothEntries() async throws {
        let h = harness()
        // Both merge onto the same base (no catalog yet) and sign seq 1 and seq 2.
        let first = try await prepare(h, .list(publication("rec-a")))
        let second = try await prepare(h, .list(publication("rec-b")))
        XCTAssertEqual(h.seqs.highest(sub: sub), 2)

        try await commit(h, first)
        let firstEnvelope = try unwrapped(await h.stub.currentEnvelope)
        // Saving the second as signed would replace the first: the base check merges again instead.
        try await commit(h, second)

        let requests = await lines(h)
        XCTAssertEqual(requests, [
            "GET /v2/catalogs/\(sub)",
            "GET /v2/catalogs/\(sub)",
            // The first commit: still no pointer, so it saves.
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
            // The second: the pointer moved, so it merges onto the first one's catalog and signs again.
            "GET /v2/catalogs/\(sub)",
            documentLine(firstEnvelope),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ])
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed, [["rec-a"], ["rec-a", "rec-b"]])
        let stored = try unwrapped(await h.stub.v2Pointer)
        XCTAssertEqual(stored.seq, 3, "re-signed once, above both signed seqs")
        XCTAssertEqual(h.fake.prompts.count, 3, "the second commit re-signed once")
        XCTAssertEqual(h.fake.prompts.last?.challenge, CatalogSigner.challenge(for: stored.bytes))
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving,
                                         .readingCatalog, .signing, .saving, .signing, .saving])
    }

    func testABaseMovedByAnotherPublishReRunsOnce() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        // This device used seqs up to 9 earlier, so it signs seq 10 over seq 3.
        h.seqs.record(sub: sub, seq: 9)
        let prepared = try await prepare(h, .list(publication("rec-b")))
        let before = await h.stub.requests.count

        // Another device publishes rec-x at seq 4 during the upload. Seq 10 is above it, so the seq alone doesn't show
        // that the catalog moved: the base check does.
        let moved = try await seed(h, seq: 4, listing: ["rec-a", "rec-x"])
        try await commit(h, prepared)

        let requests = await lines(h, from: before)
        XCTAssertEqual(requests, [
            "GET /v2/catalogs/\(sub)",
            documentLine(moved),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ], "the re-run merges onto the catalog the base check found; the stale bundle is never sent")
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed, [["rec-a", "rec-b", "rec-x"]])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 11)
        XCTAssertEqual(h.fake.prompts.count, 2, "one extra prompt")
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving, .signing, .saving])
    }

    func testAConflictAtTheCommitReRunsOnceAndASecondThrows() async throws {
        // A 409 on the prepared bundle: one re-run from a fresh read.
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication("rec-b")))
        let before = await h.stub.requests.count
        let winner = try await CatalogFixtures.envelope(listing: ["rec-a", "rec-x"])
        await h.stub.raceNextV2Put(seq: 4, envelope: winner)
        try await commit(h, prepared)
        let requests = await lines(h, from: before)
        XCTAssertEqual(requests, [
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
            "GET /v2/catalogs/\(sub)",
            documentLine(winner),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 5)
        XCTAssertEqual(h.fake.prompts.count, 2)

        // A second 409 throws the conflict after two PUTs.
        let twice = harness()
        try await seed(twice, seq: 9, listing: ["rec-a"])
        let doomed = try await prepare(twice, .list(publication("rec-b")))
        await twice.stub.failV2Puts(status: 409, error: "seq must be greater than 9", times: 2)
        do {
            try await commit(twice, doomed)
            XCTFail("expected the conflict")
        } catch {
            XCTAssertEqual(error as? CatalogTagError, .httpFailure(409, "seq must be greater than 9"))
            XCTAssertEqual(IrohPublishError(catalogError: error), .catalogConflict)
        }
        let twicePuts = await v2Puts(twice).count
        XCTAssertEqual(twicePuts, 2, "no third attempt")
        XCTAssertEqual(twice.fake.prompts.count, 2)

        // A moved base uses up the re-run, so a 409 on the re-run's PUT throws.
        let moved = harness()
        try await seed(moved, seq: 3, listing: ["rec-a"])
        let late = try await prepare(moved, .list(publication("rec-b")))
        try await seed(moved, seq: 4, listing: ["rec-a", "rec-x"])
        await moved.stub.failV2Puts(status: 409, error: "seq must be greater than 4", times: 1)
        await expect(.httpFailure(409, "seq must be greater than 4")) { try await commit(moved, late) }
        let movedPuts = await v2Puts(moved).count
        XCTAssertEqual(movedPuts, 1, "the stale bundle never went; the re-run's one PUT conflicted")
        XCTAssertEqual(moved.fake.prompts.count, 2)
    }

    func testAnUnchangedPrepareCommitsNothingUnlessTheBaseMoved() async throws {
        let h = harness()
        try await seed(h, seq: 1, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication("rec-a")))
        await assertNothingSigned(h, "unchanged prepare")
        let before = await h.stub.requests.count
        try await commit(h, prepared)
        let requests = await lines(h, from: before)
        XCTAssertEqual(requests, ["GET /v2/catalogs/\(sub)"], "the base check, and no PUT")
        XCTAssertTrue(h.sealer.seals.isEmpty)

        // The base moved so that the change applies: an unlisted removal seals, signs and saves as the re-run.
        let moved = harness()
        try await seed(moved, seq: 1, listing: ["rec-a"])
        let removal = try await prepare(moved, .remove(contentID: "rec-z"))
        XCTAssertTrue(moved.fake.prompts.isEmpty)
        let listed = try await seed(moved, seq: 2, listing: ["rec-a", "rec-z"])
        let movedBefore = await moved.stub.requests.count
        try await commit(moved, removal)
        let movedLines = await lines(moved, from: movedBefore)
        XCTAssertEqual(movedLines, [
            "GET /v2/catalogs/\(sub)",
            documentLine(listed),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ])
        let sent = try await putContentIDs(moved)
        XCTAssertEqual(sent, [["rec-a"]])
        let stored = await moved.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 3)
        XCTAssertEqual(moved.fake.prompts.count, 1)
    }

    func testACommitRefusedForItsPasskeyIsSpentAndTheRetrySignsAgain() async throws {
        let issuerMismatch = "invalid bundle: credential issuer mismatch"
        let refusals: [(status: Int, error: String, thrown: CatalogTagError)] = [
            (403, "passkey credential revoked", .passkeyRefused),
            (422, issuerMismatch, .httpFailure(422, issuerMismatch)),
        ]
        for refusal in refusals {
            let context = "\(refusal.status) \(refusal.error)"
            let h = harness()
            let prepared = try await prepare(h, .list(publication("rec-a")))
            await h.stub.failV2Puts(status: refusal.status, error: refusal.error, times: 1)

            await expect(refusal.thrown, context) { try await commit(h, prepared) }
            XCTAssertTrue(prepared.isSpent, context)

            // The retry can't send the refused bundle: it reads, merges, seals and signs afresh.
            try await commit(h, prepared)
            XCTAssertFalse(prepared.isSpent, context)
            XCTAssertEqual(h.fake.prompts.count, 2, context)
            XCTAssertEqual(h.sealer.envelopeSeals.count, 2, context)
            let identityLines = await h.identity.requests.map(\.line)
            XCTAssertEqual(identityLines, [
                "GET /authenticate", "POST /passkeys/credential-attestation",
                "GET /authenticate", "POST /passkeys/credential-attestation",
            ], "\(context): the retry's signature asks for its own attestation")
            let puts = await v2Puts(h).count
            XCTAssertEqual(puts, 2, context)
            let stored = await h.stub.v2Pointer?.seq
            XCTAssertEqual(stored, 2, "\(context): above the refused bundle's seq")
        }
    }

    func testAReRunRunsTheCheckAgainAndItsRefusalSendsNothing() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        let prepared = try await prepare(h, .list(publication("rec-b")))
        // During the upload another device lists a recording this device has no manifest for.
        let elsewhere = try await CatalogFixtures.entry("rec-x", hash: String(repeating: "99", count: 32), title: "Away")
        await h.stub.setPointer(
            seq: 4, envelope: try await CatalogFixtures.envelope([try await CatalogFixtures.entry("rec-a"), elsewhere]))

        await expect(.missingManifest(contentID: "rec-x", title: "Away")) { try await commit(h, prepared) }
        let puts = await v2Puts(h).count
        XCTAssertEqual(puts, 0)
        XCTAssertEqual(h.fake.prompts.count, 1, "no second prompt for a refused re-run")
    }

    // MARK: - The read after the signature

    func testABaseThatMovesWhileUpsertsPromptIsOpenIsMergedAgain() async throws {
        let h = harness()
        let first = try await seed(h, seq: 3, listing: ["rec-a"])
        // This device used seqs up to 9, so it signs seq 10, above the other device's 4.
        h.seqs.record(sub: sub, seq: 9)
        let moved = try await CatalogFixtures.envelope(listing: ["rec-a", "rec-x"])
        let stub = h.stub
        let fake = h.fake
        fake.whileOpen = {
            if fake.prompts.count == 1 { await stub.setPointer(seq: 4, envelope: moved) }
        }

        try await upsert(h, publication("rec-b"))

        let requests = await lines(h)
        XCTAssertEqual(requests, [
            "GET /v2/catalogs/\(sub)",
            documentLine(first),
            "GET /v2/catalogs/\(sub)",
            documentLine(moved),
            "GET /v2/catalogs/\(sub)",
            "PUT /v2/catalogs/\(sub)",
        ], "the bundle signed over seq 3 is never sent")
        let listed = try await putContentIDs(h)
        XCTAssertEqual(listed, [["rec-a", "rec-b", "rec-x"]])
        let stored = await h.stub.v2Pointer?.seq
        XCTAssertEqual(stored, 11)
        XCTAssertEqual(h.fake.prompts.count, 2)
        XCTAssertEqual(h.phases.phases, [.readingCatalog, .signing, .saving, .signing, .saving])
    }

    func testABaseThatMovesWhileTheReRunsPromptIsOpenThrowsTheConflict() async throws {
        let h = harness()
        try await seed(h, seq: 3, listing: ["rec-a"])
        h.seqs.record(sub: sub, seq: 9)
        let prepared = try await prepare(h, .list(publication("rec-b")))
        // Another device saves during the upload, and a third time while the re-run's sheet is open.
        try await seed(h, seq: 4, listing: ["rec-a", "rec-x"])
        let third = try await CatalogFixtures.envelope(listing: ["rec-a", "rec-x", "rec-y"])
        let stub = h.stub
        let fake = h.fake
        fake.whileOpen = {
            if fake.prompts.count == 2 { await stub.setPointer(seq: 5, envelope: third) }
        }

        do {
            try await commit(h, prepared)
            XCTFail("expected the conflict")
        } catch {
            XCTAssertEqual(error as? CatalogTagError, .baseMoved)
            XCTAssertEqual(IrohPublishError(catalogError: error), .catalogConflict)
        }
        let puts = await v2Puts(h).count
        XCTAssertEqual(puts, 0, "neither bundle is sent over a moved base")
        XCTAssertEqual(h.fake.prompts.count, 2, "no third attempt")
        let stored = await h.stub.currentEnvelope
        XCTAssertEqual(stored, third, "the other device's catalog stands")
    }

    // MARK: - The live read

    func testReadLiveCatalogOpensTheEnvelopeWithTheBearerAndNoPrompt() async throws {
        let h = harness(deviceToken: "device-token-1")
        let entries = [try await CatalogFixtures.entry("rec-a"), try await CatalogFixtures.entry("rec-b")]
        let envelope = try await CatalogFixtures.envelope(entries)
        await h.stub.setPointer(seq: 4, envelope: envelope)

        let catalog = try await h.service.readLiveCatalog()

        XCTAssertEqual(catalog.owner, sub)
        XCTAssertEqual(catalog.envelopeHash, CatalogStub.hash(envelope))
        XCTAssertEqual(catalog.envelopeAttribute, CatalogFixtures.campaignFQN, "what the stored envelope is sealed under")
        XCTAssertEqual(catalog.entries.map(\.entry), entries)
        XCTAssertEqual(catalog.entries.map { $0.metadata?.title }, ["Studio session", "Studio session"])
        XCTAssertEqual(h.sealer.bulkOpens.map(\.ztdfs), [entries.map(\.metadata)], "one bulk rewrap for the metadata")
        XCTAssertEqual(h.sealer.bulkOpens.map(\.token), [Self.validToken])
        let requests = await h.stub.requests
        XCTAssertEqual(requests.map(\.line), ["GET /v2/catalogs/\(sub)", documentLine(envelope)])
        let read = try XCTUnwrap(requests.first)
        XCTAssertEqual(read.headers["Authorization"], "Bearer \(Self.validToken)")
        XCTAssertEqual(read.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(read.headers["Cache-Control"], "no-cache")
        for request in requests {
            XCTAssertEqual(request.method, "GET")
            XCTAssertNil(request.headers["X-Entity-Token"], request.line)
            XCTAssertNil(request.headers["X-Auth-Token"], request.line)
        }
        XCTAssertNil(requests.last?.headers["Authorization"], "the envelope fetch carries no token")
        XCTAssertEqual(h.sealer.opens.map(\.token), [Self.validToken])
        XCTAssertEqual(h.fake.prompts.count, 0, "no passkey prompt")
        let identityRequests = await h.identity.requests.count
        XCTAssertEqual(identityRequests, 0)
        XCTAssertNil(h.seqs.highest(sub: sub), "no seq recorded")
        XCTAssertTrue(h.deviceToken.calls.isEmpty)
    }

    func testReadLiveCatalogIsEmptyOnA404AndNotEntitledOnA403() async throws {
        let h = harness()
        let pointers = PointerLog()
        let empty = try await h.service.readLiveCatalog(onPointer: { await pointers.append($0) })
        XCTAssertEqual(empty, LiveCatalog(owner: sub))
        XCTAssertNil(empty.envelopeHash)
        XCTAssertNil(empty.envelopeAttribute)
        let lines = await lines(h)
        XCTAssertEqual(lines, ["GET /v2/catalogs/\(sub)"])
        XCTAssertTrue(h.sealer.opens.isEmpty && h.sealer.bulkOpens.isEmpty, "nothing to open")
        XCTAssertTrue(pointers.hashes.isEmpty, "no pointer to report")

        let denied = harness()
        await denied.stub.setV2Response(status: 403, body: Data(#"{"error":"not entitled to catalog"}"#.utf8))
        await expect(.notEntitledToCatalog) { _ = try await denied.service.readLiveCatalog() }

        let invalid = harness()
        await invalid.stub.setV2Response(status: 401, body: Data(#"{"error":"unauthorized"}"#.utf8))
        await expect(.httpFailure(401, "unauthorized")) { _ = try await invalid.service.readLiveCatalog() }
    }

    func testReadLiveCatalogNeedsAnUnexpiredTokenAndASub() async throws {
        let cases: [(String, String?, String?, CatalogTagError)] = [
            ("no token", nil, sub, .notAuthenticated),
            ("no sub", Self.validToken, nil, .notAuthenticated),
            ("expired", TestTokens.token(sub: sub, exp: 1_792_371_723), sub, .tokenExpired),
        ]
        for (reason, token, subject, expected) in cases {
            let h = harness(token: token, subject: subject)
            await expect(expected, reason) { _ = try await h.service.readLiveCatalog() }
            let requests = await h.stub.requests
            XCTAssertTrue(requests.isEmpty, "\(reason): no request")
        }
    }

    func testReadLiveCatalogThrowsOnAnUnreadablePointerOrEnvelope() async throws {
        let h = harness()
        await h.stub.setV2Response(status: 200, body: Data("not a bundle".utf8))
        await expect(.catalogUnreadable) { _ = try await h.service.readLiveCatalog() }
        let requests = await lines(h)
        XCTAssertEqual(requests, ["GET /v2/catalogs/\(sub)"])

        // A pointer read that fails with another status throws it.
        let down = harness()
        await down.stub.setV2Response(status: 502, body: Data(#"{"error":"decision unavailable"}"#.utf8))
        await expect(.httpFailure(502, "decision unavailable")) { _ = try await down.service.readLiveCatalog() }

        // An envelope that doesn't arrive, won't open, or is another owner's is unreadable.
        let missing = harness()
        let unstored = try await CatalogFixtures.envelope(listing: ["rec-a"])
        let pointer = try CatalogPointer(owner: sub, seq: 3, catalogHash: CatalogStub.hash(unstored),
                                         catalogSize: unstored.count, indexHash: Self.indexHash,
                                         issuedAt: Self.now)
        await missing.stub.setV2Response(status: 200, body: CatalogSigningFixtures.bundle(pointer: pointer.bytes).encoded())
        await expect(.catalogUnreadable, "missing envelope") { _ = try await missing.service.readLiveCatalog() }

        let sealed = harness()
        try await seed(sealed, seq: 2, listing: ["rec-a"])
        sealed.sealer.failOpens(with: KASRewrapError.accessDenied("forbidden"))
        await expect(.catalogUnreadable, "won't open") { _ = try await sealed.service.readLiveCatalog() }

        let foreign = harness()
        await foreign.stub.setPointer(
            seq: 2, envelope: try await CatalogFixtures.envelope(listing: ["rec-a"], owner: TestTokens.owner))
        await expect(.catalogUnreadable, "another owner") { _ = try await foreign.service.readLiveCatalog() }
    }

    func testReadLiveCatalogRunsWhileAPromptIsOpen() async throws {
        let h = harness()
        try await seed(h, seq: 1, listing: ["rec-a"])
        let service = h.service
        let probe = LiveReadProbe()
        h.fake.whileOpen = {
            // The upsert waits on this prompt; a read queued behind it could not finish here.
            let read = Task { @MainActor in probe.catalog = try? await service.readLiveCatalog() }
            var waited = 0
            while probe.catalog == nil, waited < 500 {
                try? await Task.sleep(for: .milliseconds(10))
                waited += 1
            }
            probe.duringPrompt = probe.catalog
            read.cancel()
        }

        try await upsert(h, publication("rec-b"))

        XCTAssertEqual(probe.duringPrompt?.entries.map(\.contentID), ["rec-a"], "the read finished while the prompt was open")
    }

    func testReadLiveCatalogOpensEveryEntrysMetadataInOneBulkRewrap() async throws {
        let h = harness()
        let first = try await CatalogFixtures.entry("rec-a", title: "First session")
        let denied = try await CatalogFixtures.entry("rec-b", title: "Second session")
        let unbound = try await CatalogFixtures.entry("rec-c", title: "Third session", metadataVersion: 2)
        let envelope = try await CatalogFixtures.envelope([first, denied, unbound])
        await h.stub.setPointer(seq: 3, envelope: envelope)
        h.sealer.deny(denied.metadata)
        let pointers = PointerLog()
        let sealer = h.sealer

        let catalog = try await h.service.readLiveCatalog(onPointer: { hash in
            await pointers.append(hash, opensSeen: sealer.opens.count + sealer.bulkOpens.count)
        })

        XCTAssertEqual(catalog.entries.map(\.contentID), ["rec-a", "rec-b", "rec-c"], "every entry is listed, in order")
        XCTAssertEqual(catalog.entries.map { $0.metadata?.title }, ["First session", nil, nil],
                       "a denied entry and an unbound payload have no metadata")
        XCTAssertEqual(h.sealer.bulkOpens.count, 1, "one bulk rewrap, not one per entry")
        XCTAssertEqual(h.sealer.bulkOpens.first?.ztdfs, [first.metadata, denied.metadata, unbound.metadata])
        XCTAssertEqual(h.sealer.opens.map(\.ztdf), [envelope], "the envelope's own rewrap")
        let lines = await lines(h)
        XCTAssertEqual(lines, ["GET /v2/catalogs/\(sub)", documentLine(envelope)], "metadata needs no request of its own")
        // The pointer is reported before anything is opened.
        XCTAssertEqual(pointers.hashes, [CatalogStub.hash(envelope)])
        XCTAssertEqual(pointers.opensSeen, [0])
        XCTAssertEqual(h.fake.prompts.count, 0)
    }

    func testReadLiveCatalogMarksObsoleteEntries() async throws {
        let h = harness()
        try h.manifests.store(CatalogFixtures.rsaRecordingManifest, for: CatalogFixtures.hashC)
        let envelope = try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-new"),
            try await CatalogFixtures.entry("rec-old", legacyRSAMetadata: true),
            try await CatalogFixtures.entry("rec-rsa", hash: CatalogFixtures.hashC),
        ])
        await h.stub.setPointer(seq: 3, envelope: envelope)

        let catalog = try await h.service.readLiveCatalog()

        let conditions = Dictionary(uniqueKeysWithValues: catalog.entries.map { ($0.contentID, $0.conditions) })
        XCTAssertEqual(conditions, ["rec-new": [], "rec-old": [.obsoleteCrypto], "rec-rsa": [.obsoleteCrypto]],
                       "RSA metadata marks rec-old; the kept RSA manifest of its payload marks rec-rsa")

        // An ordinary read of the same entries, none of them marked: inspection adds no request and no KAS call.
        let plain = harness()
        let plainEnvelope = try await CatalogFixtures.envelope([
            try await CatalogFixtures.entry("rec-new"),
            try await CatalogFixtures.entry("rec-old"),
            try await CatalogFixtures.entry("rec-rsa", hash: CatalogFixtures.hashC),
        ])
        await plain.stub.setPointer(seq: 3, envelope: plainEnvelope)
        let plainCatalog = try await plain.service.readLiveCatalog()
        XCTAssertEqual(plainCatalog.entries.map(\.conditions), [[], [], []])

        let markedLines = await lines(h)
        let plainLines = await lines(plain)
        XCTAssertEqual(markedLines, ["GET /v2/catalogs/\(sub)", documentLine(envelope)], "inspection sends no request")
        XCTAssertEqual(plainLines, ["GET /v2/catalogs/\(sub)", documentLine(plainEnvelope)])
        XCTAssertEqual(h.sealer.opens.count, plain.sealer.opens.count, "inspection opens nothing")
        XCTAssertEqual(h.sealer.bulkOpens.map(\.ztdfs.count), plain.sealer.bulkOpens.map(\.ztdfs.count),
                       "inspection rewraps nothing")
        let identityRequests = await h.identity.requests.count
        XCTAssertEqual(identityRequests, 0)
        XCTAssertTrue(h.deviceToken.calls.isEmpty)
        XCTAssertEqual(h.fake.prompts.count, 0)
    }

    func testAKASThatRefusesTheTokenOnTheReadNeedsASignIn() async throws {
        let envelopeRefused = harness()
        try await seed(envelopeRefused, seq: 2, listing: ["rec-a"])
        envelopeRefused.sealer.failOpens(with: KASRewrapError.authenticationFailed("expired"))
        await expect(.tokenExpired, "the envelope's rewrap") { _ = try await envelopeRefused.service.readLiveCatalog() }

        let metadataRefused = harness()
        try await seed(metadataRefused, seq: 2, listing: ["rec-a"])
        metadataRefused.sealer.failBulkOpens(with: BulkRewrapError.authenticationFailed)
        await expect(.tokenExpired, "the bulk rewrap") { _ = try await metadataRefused.service.readLiveCatalog() }

        // A publish's merge has its own error for the same refusal.
        await expect(.catalogUnopenable, "a publish") { try await upsert(envelopeRefused, publication("rec-b")) }
        await assertNothingSigned(envelopeRefused)
    }

    func testAWholeBulkFailureFailsTheRead() async throws {
        // Any other failure of the whole call gives no entry an outcome: the catalog is unreadable, never a catalog of
        // untitled recordings.
        let unreadable: [(String, any Error)] = [
            ("forbidden", BulkRewrapError.forbidden),
            ("rejected", BulkRewrapError.requestRejected),
            ("malformed", BulkRewrapError.malformedResponse),
            ("no session key", BulkRewrapError.missingSessionKey),
            ("another 4xx", BulkRewrapError.httpError(400)),
            ("a redirect", BulkRewrapError.httpError(302)),
            ("too large", BulkRewrapError.requestTooLarge(4_000_000)),
            ("untrusted KAS", CatalogTDFError.untrustedKAS),
        ]
        for (reason, failure) in unreadable {
            let h = harness()
            try await seed(h, seq: 2, listing: ["rec-a", "rec-b"])
            h.sealer.failBulkOpens(with: failure)
            await expect(.catalogUnreadable, reason) { _ = try await h.service.readLiveCatalog() }
            XCTAssertEqual(h.sealer.bulkOpens.count, 1, reason)
        }

        // A KAS that can't be reached, or a cancelled read: the error passes through, as the envelope's does.
        let passed: [(String, any Error)] = [
            ("offline", URLError(.notConnectedToInternet)),
            ("KAS 503", BulkRewrapError.httpError(503)),
            ("no access check", BulkRewrapError.accessCheckUnavailable),
            ("cancelled", CancellationError()),
        ]
        for (reason, failure) in passed {
            let h = harness()
            try await seed(h, seq: 2, listing: ["rec-a"])
            h.sealer.failBulkOpens(with: failure)
            do {
                _ = try await h.service.readLiveCatalog()
                XCTFail("\(reason): expected the read to fail")
            } catch {
                XCTAssertNil(error as? CatalogTagError, "\(reason): \(error)")
                XCTAssertEqual(String(describing: error), String(describing: failure), reason)
            }
        }
    }
}

/// What a live read saw while a prompt was open.
@MainActor private final class LiveReadProbe {
    var catalog: LiveCatalog?
    var duringPrompt: LiveCatalog?
}

/// The envelope hashes a live read reported.
@MainActor private final class PointerLog {
    private(set) var hashes: [String] = []
    /// How many opens the sealer had seen when each pointer was reported.
    private(set) var opensSeen: [Int] = []

    func append(_ hash: String, opensSeen opens: Int = 0) {
        hashes.append(hash)
        opensSeen.append(opens)
    }
}

/// Counts the upserts the concurrency test has called, and what each prompt saw.
@MainActor private final class UpsertProbe {
    private(set) var started = 0
    var startedAtPrompts: [Int] = []

    func markStarted() { started += 1 }
}

/// A clock that answers `first` on its first read and `later` on every read after it.
private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private let first: Date
    private let later: Date

    init(first: Date, later: Date) {
        self.first = first
        self.later = later
    }

    func read() -> Date {
        lock.withLock {
            reads += 1
            return reads == 1 ? first : later
        }
    }
}

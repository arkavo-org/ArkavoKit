import CryptoKit
import os
import XCTest
@testable import ArkavoC2PA
@testable import ArkavoC2PAVerify

/// Reading signed files and caller-computed hashes back via `POST /c2pa/v1/validate`.
final class C2PAVerifierTests: XCTestCase {
    private var directory: URL!
    private var requests: [(URLRequest, Data?)] = []

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("C2PAVerifierTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        requests = []
        StubURLProtocol.handler = { [unowned self] request, body in
            requests.append((request, body))
            return (200, Self.validBody)
        }
    }

    override func tearDownWithError() throws {
        StubURLProtocol.handler = nil
        StubURLProtocol.responseHeaders = [:]
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - No manifest & zero network outside verify

    func testInitAndHasManifestMakeNoNetworkRequests() async throws {
        let signed = try await sign("in.mov", jumbf: Self.manifestStore(200))
        _ = verifier()
        XCTAssertTrue(try C2PAVerifier.hasManifest(signed))
        XCTAssertTrue(requests.isEmpty, "init and hasManifest must never touch the network")
    }

    func testAFileWithoutAManifestIsNoManifestWithoutARequest() async throws {
        let unsigned = try write("plain.mov", makeMovie(payloadSize: 300, moovFirst: false).bytes)

        XCTAssertFalse(try C2PAVerifier.hasManifest(unsigned))
        let result = try await verifier().verify(unsigned)

        XCTAssertEqual(result, .noManifest)
        XCTAssertTrue(requests.isEmpty, "no manifest means no network call")
    }

    // MARK: - File-based request

    func testVerifySendsTheManifestStoreAndTheHashOfTheBytesOutsideTheBox() async throws {
        let jumbf = Self.manifestStore(200)
        let signed = try await sign("in.mov", jumbf: jumbf)

        _ = try await verifier().verify(signed)

        let (request, body) = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://signer.test/c2pa/v1/validate")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Entity-Token"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        XCTAssertEqual((json["manifest"] as? String).flatMap { Data(base64Encoded: $0) }, jumbf)
        XCTAssertNil(json["collection_hashes"])

        let bytes = try Data(contentsOf: signed)
        let box = try XCTUnwrap(Self.manifestBoxRange(in: bytes))
        XCTAssertEqual(box.count, C2PAManifestBox.headerSize + jumbf.count)
        XCTAssertEqual(json["content_hash"] as? String, Self.sha256Hex(bytes, excluding: box))
        let ranges = try XCTUnwrap(json["exclusion_ranges"] as? [[String: Any]])
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges.first?["start"] as? Int, box.lowerBound)
        XCTAssertEqual(ranges.first?["end"] as? Int, box.upperBound)
        XCTAssertEqual(ranges.first?["box_type"] as? String, "uuid")
    }

    // MARK: - Generalized BMFF layouts (third-party signers, padded boxes, non-arks positions)

    func testPaddedManifestBoxExtractsStoreAndExcludesFullBoxRange() async throws {
        let jumbf = Self.manifestStore(200)
        let signed = try await sign("in.mov", jumbf: jumbf, reservation: 4096)

        let result = try await verifier().verify(signed)
        guard case .valid = result else { return XCTFail("expected .valid, got \(result)") }

        let (_, body) = try XCTUnwrap(requests.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        XCTAssertEqual((json["manifest"] as? String).flatMap { Data(base64Encoded: $0) }, jumbf)

        let bytes = try Data(contentsOf: signed)
        let box = try XCTUnwrap(Self.manifestBoxRange(in: bytes))
        XCTAssertEqual(box.count, 4096)
        XCTAssertEqual(json["content_hash"] as? String, Self.sha256Hex(bytes, excluding: box))
        let ranges = try XCTUnwrap(json["exclusion_ranges"] as? [[String: Any]])
        XCTAssertEqual(ranges.first?["start"] as? Int, box.lowerBound)
        XCTAssertEqual(ranges.first?["end"] as? Int, box.upperBound)
    }

    func testManifestBoxAtNonFtypTopLevelPositionValidatesWithItsActualRange() async throws {
        let jumbf = Self.manifestStore(200)
        let movie = makeMovie(payloadSize: 300, moovFirst: true)
        let manifestBox = C2PAManifestBox.make(jumbf: jumbf, size: 1024)
        // Put the C2PA uuid box at the end of the file (after ftyp, moov, mdat)
        let combined = movie.bytes + manifestBox
        let fileURL = try write("trailing-manifest.mov", combined)

        let result = try await verifier().verify(fileURL)
        guard case .valid = result else { return XCTFail("expected .valid, got \(result)") }

        let (_, body) = try XCTUnwrap(requests.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        XCTAssertEqual((json["manifest"] as? String).flatMap { Data(base64Encoded: $0) }, jumbf)
        let expectedRange = movie.bytes.count..<combined.count
        XCTAssertEqual(json["content_hash"] as? String, Self.sha256Hex(combined, excluding: expectedRange))
        let ranges = try XCTUnwrap(json["exclusion_ranges"] as? [[String: Any]])
        XCTAssertEqual(ranges.first?["start"] as? Int, expectedRange.lowerBound)
        XCTAssertEqual(ranges.first?["end"] as? Int, expectedRange.upperBound)
    }

    func testManifestBoxWith64BitSizeHeaderValidates() async throws {
        let jumbf = Self.manifestStore(128)
        let baseBox = C2PAManifestBox.make(jumbf: jumbf)
        var largeBox = Self.bigEndian(UInt32(1)) + Data("uuid".utf8) + Self.bigEndian(UInt64(baseBox.count + 8))
        largeBox.append(baseBox.dropFirst(8))

        let movie = makeMovie(payloadSize: 120, moovFirst: false)
        let combined = movie.bytes + largeBox
        let fileURL = try write("large-uuid.mp4", combined)

        let result = try await verifier().verify(fileURL)
        guard case .valid = result else { return XCTFail("expected .valid, got \(result)") }

        let (_, body) = try XCTUnwrap(requests.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        XCTAssertEqual((json["manifest"] as? String).flatMap { Data(base64Encoded: $0) }, jumbf)
        let expectedRange = movie.bytes.count..<combined.count
        XCTAssertEqual(json["content_hash"] as? String, Self.sha256Hex(combined, excluding: expectedRange))
        let ranges = try XCTUnwrap(json["exclusion_ranges"] as? [[String: Any]])
        XCTAssertEqual(ranges.first?["start"] as? Int, expectedRange.lowerBound)
        XCTAssertEqual(ranges.first?["end"] as? Int, expectedRange.upperBound)
    }

    func testManifestBoxExtendingToEOFWithZeroSizeValidates() async throws {
        let jumbf = Self.manifestStore(96)
        var eofBox = C2PAManifestBox.make(jumbf: jumbf, size: 512)
        eofBox.replaceSubrange(0..<4, with: Self.bigEndian(UInt32(0)))

        let movie = makeMovie(payloadSize: 120, moovFirst: false)
        let combined = movie.bytes + eofBox
        let fileURL = try write("eof-uuid.m4a", combined)

        let result = try await verifier().verify(fileURL)
        guard case .valid = result else { return XCTFail("expected .valid, got \(result)") }

        let (_, body) = try XCTUnwrap(requests.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        XCTAssertEqual((json["manifest"] as? String).flatMap { Data(base64Encoded: $0) }, jumbf)
        let expectedRange = movie.bytes.count..<combined.count
        let ranges = try XCTUnwrap(json["exclusion_ranges"] as? [[String: Any]])
        XCTAssertEqual(ranges.first?["start"] as? Int, expectedRange.lowerBound)
        XCTAssertEqual(ranges.first?["end"] as? Int, expectedRange.upperBound)
    }

    func testManifestBoxAlongsideC2PAMerkleUUIDBoxValidates() async throws {
        let jumbf = Self.manifestStore(80)
        var merklePayload = Data()
        merklePayload.append(C2PAManifestBox.c2paUUID)
        merklePayload.append(contentsOf: [0, 0, 0, 0])
        merklePayload.append(contentsOf: Array("merkle".utf8) + [0])
        merklePayload.append(Data(repeating: 0xAA, count: 16))
        let merkleBox = box("uuid", merklePayload)
        let manifestBox = C2PAManifestBox.make(jumbf: jumbf)

        let movie = makeMovie(payloadSize: 120, moovFirst: false)
        let combined = movie.bytes + merkleBox + manifestBox
        let fileURL = try write("with-merkle.mp4", combined)

        let result = try await verifier().verify(fileURL)
        guard case .valid = result else { return XCTFail("expected .valid, got \(result)") }
        XCTAssertEqual(requests.count, 1)
    }

    // MARK: - Damaged / Malformed containers rejected locally

    func testManifestBoxWithNonZeroTrailingGarbageIsInvalidWithoutARequest() async throws {
        let jumbf = Self.manifestStore(100)
        var padded = C2PAManifestBox.make(jumbf: jumbf, size: 512)
        padded[padded.count - 1] = 0xFF
        let movie = makeMovie(payloadSize: 120, moovFirst: false)

        try await assertInvalidWithoutARequest(movie.bytes + padded)
    }

    func testMultipleManifestBoxesAreInvalidWithoutARequest() async throws {
        let manifestBox = C2PAManifestBox.make(jumbf: Self.manifestStore(64))
        let movie = makeMovie(payloadSize: 120, moovFirst: false)

        try await assertInvalidWithoutARequest(movie.bytes + manifestBox + manifestBox)
    }

    func testASignedFileWithABytePastTheLastBoxIsInvalidNotNoManifest() async throws {
        var bytes = try Data(contentsOf: try await sign("in.mov", jumbf: Self.manifestStore(200)))
        bytes.append(0)
        let damaged = try write("damaged.mov", bytes)

        XCTAssertTrue(try C2PAVerifier.hasManifest(damaged))
        try await assertInvalidWithoutARequest(bytes)
    }

    func testATruncatedSignedFileIsInvalidNotNoManifest() async throws {
        let bytes = try Data(contentsOf: try await sign("in.mov", jumbf: Self.manifestStore(200)))
        let truncated = try write("truncated.mov", bytes.dropLast(10))

        XCTAssertTrue(try C2PAVerifier.hasManifest(truncated))
        try await assertInvalidWithoutARequest(bytes.dropLast(10))
    }

    func testAMalformedManifestBoxIsInvalidWithoutARequest() async throws {
        let movie = makeMovie(payloadSize: 64, moovFirst: false)
        let input = try write("in.mov", movie.bytes)
        let output = directory.appendingPathComponent("signed.mov")
        _ = try await C2PAServerSigner(reservation: 1024) { _ in Data(repeating: 0x42, count: 100) }
            .sign(inputFile: input, outputFile: output, metadata: metadata())

        let result = try await verifier().verify(output)

        guard case .invalid(let errors, _) = result else { return XCTFail("expected .invalid, got \(result)") }
        XCTAssertFalse(errors.isEmpty)
        XCTAssertTrue(requests.isEmpty)
    }

    func testOversizedManifestBoxIsInvalidWithoutARequest() async throws {
        // An EOF (size=0) C2PA uuid box whose size exceeds C2PAVerifier.maxBoxSize (16 MiB)
        let ftyp = box("ftyp", Data("qt  \0\0\0\0qt  ".utf8))
        var header = Data()
        header.append(Self.bigEndian(UInt32(0))) // runs to EOF
        header.append(contentsOf: Array("uuid".utf8))
        header.append(C2PAManifestBox.c2paUUID)
        let url = directory.appendingPathComponent("oversized.mov")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: ftyp)
        try handle.write(contentsOf: header)
        try handle.truncate(atOffset: UInt64(ftyp.count) + C2PAVerifier.maxBoxSize + 64)
        try handle.close()

        let result = try await verifier().verify(url)
        guard case .invalid(let errors, _) = result else { return XCTFail("expected .invalid, got \(result)") }
        XCTAssertFalse(errors.isEmpty)
        XCTAssertTrue(requests.isEmpty)
    }

    func testATamperedMediaByteChangesTheHashSent() async throws {
        let signed = try await sign("in.mov", jumbf: Self.manifestStore(200))
        _ = try await verifier().verify(signed)

        var bytes = try Data(contentsOf: signed)
        let mdat = try XCTUnwrap(mdatPayloadRange(bytes))
        bytes[mdat.lowerBound + 10] ^= 0xFF
        let tampered = try write("tampered.mov", bytes)
        _ = try await verifier().verify(tampered)

        guard requests.count == 2 else { return XCTFail("expected 2 validate requests, got \(requests.count)") }
        XCTAssertNotEqual(try contentHash(of: requests[0]), try contentHash(of: requests[1]))
        XCTAssertEqual(try contentHash(of: requests[1]), Self.sha256Hex(bytes, excluding: try XCTUnwrap(Self.manifestBoxRange(in: bytes))))
    }

    func testVerifiesMovMp4AndM4a() async throws {
        for ext in ["mov", "mp4", "m4a"] {
            let signed = try await sign("in.\(ext)", jumbf: Self.manifestStore(64))
            guard case .valid = try await verifier().verify(signed) else {
                return XCTFail("expected .valid for .\(ext)")
            }
        }
        XCTAssertEqual(requests.count, 3)
    }

    // MARK: - Caller-computed hashes API (data hash & collection hash)

    func testVerifyCallerDataHashEncodesRequestWithoutParsingPackage() async throws {
        let jumbf = Self.manifestStore(64)
        let hash = String(repeating: "ab", count: 32)
        let ranges = [C2PAExclusionRange(start: 20, end: 4116, boxType: "uuid")]
        let options = C2PAVerificationOptions(
            trustAnchorsPEM: "-----BEGIN CERTIFICATE-----\nTRUST\n-----END CERTIFICATE-----",
            tsaTrustAnchorsPEM: "-----BEGIN CERTIFICATE-----\nTSA\n-----END CERTIFICATE-----",
            validationTime: "2026-10-25T17:30:01Z"
        )
        StubURLProtocol.handler = { [unowned self] request, body in
            requests.append((request, body))
            return (200, Self.validBody(appliedOptions: [
                "trust_anchors": true,
                "tsa_trust_anchors": true,
                "validation_time": "2026-10-25T17:30:01+00:00",
            ]))
        }

        let result = try await verifier().verify(
            manifestStore: jumbf,
            contentHash: hash,
            exclusionRanges: ranges,
            options: options
        )
        guard case .valid = result else { return XCTFail("expected .valid, got \(result)") }

        let (_, body) = try XCTUnwrap(requests.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        XCTAssertEqual((json["manifest"] as? String).flatMap { Data(base64Encoded: $0) }, jumbf)
        XCTAssertEqual(json["content_hash"] as? String, hash)
        XCTAssertNil(json["collection_hashes"])
        let sentRanges = try XCTUnwrap(json["exclusion_ranges"] as? [[String: Any]])
        XCTAssertEqual(sentRanges.count, 1)
        XCTAssertEqual(sentRanges[0]["start"] as? Int, 20)
        XCTAssertEqual(sentRanges[0]["end"] as? Int, 4116)
        XCTAssertEqual(sentRanges[0]["box_type"] as? String, "uuid")
        XCTAssertEqual(json["trust_anchors"] as? String, options.trustAnchorsPEM)
        XCTAssertEqual(json["tsa_trust_anchors"] as? String, options.tsaTrustAnchorsPEM)
        XCTAssertEqual(json["validation_time"] as? String, "2026-10-25T17:30:01Z")
    }

    /// Today's arks drops options it doesn't know and validates with its own anchors at
    /// the current time; without its confirmation the verdict isn't the one asked for.
    func testOptionsTheServerDidNotConfirmThrow() async throws {
        let options = C2PAVerificationOptions(
            trustAnchorsPEM: "TRUST",
            tsaTrustAnchorsPEM: "TSA",
            validationTime: "2026-10-25T17:30:01Z"
        )
        let cases: [(applied: [String: Any]?, unconfirmed: [String])] = [
            (nil, ["trust_anchors", "tsa_trust_anchors", "validation_time"]),
            ([:], ["trust_anchors", "tsa_trust_anchors", "validation_time"]),
            (["trust_anchors": true, "tsa_trust_anchors": false, "validation_time": "2026-10-25T17:30:01Z"],
             ["tsa_trust_anchors"]),
            (["trust_anchors": true, "tsa_trust_anchors": true, "validation_time": "2026-10-25T17:30:02Z"],
             ["validation_time"]),
            (["trust_anchors": true, "tsa_trust_anchors": true, "validation_time": "not a time"],
             ["validation_time"]),
        ]
        for (applied, unconfirmed) in cases {
            StubURLProtocol.handler = { _, _ in
                (200, applied.map { Self.validBody(appliedOptions: $0) } ?? Self.validBody)
            }
            do {
                let result = try await verifier().verify(
                    manifestStore: Self.manifestStore(32),
                    contentHash: String(repeating: "a", count: 64),
                    exclusionRanges: [],
                    options: options
                )
                XCTFail("expected optionsNotApplied(\(unconfirmed)), got \(result)")
            } catch let error as C2PAVerifierError {
                XCTAssertEqual(error, .optionsNotApplied(unconfirmed))
            }
        }
    }

    func testOnlyTheOptionsSentNeedConfirming() async throws {
        StubURLProtocol.handler = { _, _ in
            // The same instant written differently; a key this kit doesn't know is ignored
            (200, Self.validBody(appliedOptions: [
                "validation_time": "2026-10-25T19:30:01.000+02:00",
                "cawg_trust_anchors": true,
            ]))
        }
        let result = try await verifier().verify(
            manifestStore: Self.manifestStore(32),
            contentHash: String(repeating: "a", count: 64),
            exclusionRanges: [],
            options: C2PAVerificationOptions(validationTime: "2026-10-25T17:30:01Z")
        )
        guard case .valid = result else { return XCTFail("expected .valid, got \(result)") }

        // No options, no confirmation needed: today's arks response
        StubURLProtocol.handler = { _, _ in (200, Self.validBody) }
        let plain = try await verifier().verify(
            manifestStore: Self.manifestStore(32),
            contentHash: String(repeating: "a", count: 64),
            exclusionRanges: [],
            options: C2PAVerificationOptions()
        )
        guard case .valid = plain else { return XCTFail("expected .valid, got \(plain)") }
    }

    func testVerifyCallerCollectionHashesEncodesZipEntriesDeterministically() async throws {
        let jumbf = Self.manifestStore(64)
        let hashes = [
            "0.payload": String(repeating: "22", count: 32),
            "0.manifest.json": String(repeating: "11", count: 32),
        ]

        let result = try await verifier().verify(manifestStore: jumbf, collectionHashes: hashes)
        guard case .valid = result else { return XCTFail("expected .valid, got \(result)") }

        let (_, body) = try XCTUnwrap(requests.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        XCTAssertEqual((json["manifest"] as? String).flatMap { Data(base64Encoded: $0) }, jumbf)
        XCTAssertNil(json["content_hash"])
        XCTAssertNil(json["exclusion_ranges"])
        let sent = try XCTUnwrap(json["collection_hashes"] as? [[String: Any]])
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0]["uri"] as? String, "0.manifest.json")
        XCTAssertEqual(sent[0]["hash"] as? String, String(repeating: "11", count: 32))
        XCTAssertEqual(sent[1]["uri"] as? String, "0.payload")
        XCTAssertEqual(sent[1]["hash"] as? String, String(repeating: "22", count: 32))
    }

    func testVerifyCallerRejectsInvalidManifestOrEmptyInputsLocally() async throws {
        let nonJumbf = Data("not-jumbf".utf8)
        let validJumbf = Self.manifestStore(32)

        guard case .invalid = try await verifier().verify(
            manifestStore: nonJumbf,
            contentHash: String(repeating: "a", count: 64),
            exclusionRanges: []
        ) else { return XCTFail("expected .invalid for non-JUMBF manifest") }

        guard case .invalid = try await verifier().verify(
            manifestStore: validJumbf,
            contentHash: "",
            exclusionRanges: []
        ) else { return XCTFail("expected .invalid for empty content hash") }

        guard case .invalid = try await verifier().verify(
            manifestStore: validJumbf,
            collectionHashes: [C2PACollectionHashEntry]()
        ) else { return XCTFail("expected .invalid for empty collection hashes") }

        XCTAssertTrue(requests.isEmpty)
    }

    // MARK: - Unified Verdict & Response Metadata

    func testAValidResponseCarriesTheProvenanceWithBackwardCompatibleDefaults() async throws {
        let signed = try await sign("in.mov", jumbf: Self.manifestStore(64))

        let result = try await verifier().verify(signed)

        let expected = C2PAProvenance(
            creator: "arkavo:0715eaff",
            signedAt: Date(timeIntervalSince1970: 1_792_949_401),
            signedAtText: "2026-10-25T17:30:01+00:00",
            aiGenerated: false,
            digitalSourceType: .screenCapture,
            actions: [C2PAProvenanceAction(
                action: "created",
                actor: "arkavo:0715eaff",
                timestamp: "2026-10-25T17:30:00Z",
                software: "Arkavo Creator 1.1"
            )],
            signer: nil,
            parentIngredient: nil,
            timestampTrusted: false
        )
        XCTAssertEqual(result, .valid(expected))
    }

    func testFullResponseDecodesSignerIdentityParentIngredientAndTimestampTrust() async throws {
        StubURLProtocol.handler = { _, _ in
            (200, Data(#"""
            {
              "valid": true,
              "errors": [],
              "creator": "arkavo:0715eaff",
              "digital_source_type": "humanEdits",
              "signed_at": "2026-10-25T17:30:01Z",
              "signer": {
                "subject": "CN=Arkavo Signing Cert, O=Arkavo",
                "issuer": "CN=Arkavo Root CA, O=Arkavo"
              },
              "parent_ingredient": {
                "title": "original.mov",
                "validation_status": "valid",
                "errors": [],
                "digital_source_type": "digitalCapture"
              },
              "timestamp_trusted": true
            }
            """#.utf8))
        }

        let result = try await verifier().verify(
            manifestStore: Self.manifestStore(32),
            contentHash: String(repeating: "a", count: 64),
            exclusionRanges: []
        )

        guard case .valid(let provenance) = result else {
            return XCTFail("expected .valid, got \(result)")
        }
        XCTAssertEqual(
            provenance.signer,
            C2PASignerIdentity(subject: "CN=Arkavo Signing Cert, O=Arkavo", issuer: "CN=Arkavo Root CA, O=Arkavo")
        )
        XCTAssertEqual(
            provenance.parentIngredient,
            C2PAParentIngredient(
                title: "original.mov",
                validationStatus: .valid,
                errors: [],
                digitalSourceType: .digitalCapture
            )
        )
        XCTAssertTrue(provenance.timestampTrusted)
    }

    func testInvalidParentIngredientForcesOverallVerdictInvalid() async throws {
        StubURLProtocol.handler = { _, _ in
            (200, Data(#"""
            {
              "valid": true,
              "errors": [],
              "creator": "arkavo:editor",
              "parent_ingredient": {
                "title": "parent.mov",
                "validation_status": "invalid",
                "errors": ["ingredient.manifest.mismatch"],
                "digital_source_type": "screenCapture"
              },
              "timestamp_trusted": true
            }
            """#.utf8))
        }

        let result = try await verifier().verify(
            manifestStore: Self.manifestStore(32),
            contentHash: String(repeating: "a", count: 64),
            exclusionRanges: []
        )

        guard case .invalid(let errors, let provenance) = result else {
            return XCTFail("expected .invalid when parent ingredient is invalid, got \(result)")
        }
        XCTAssertEqual(errors, ["ingredient.manifest.mismatch"])
        XCTAssertEqual(provenance.parentIngredient?.validationStatus, .invalid)
        XCTAssertEqual(provenance.parentIngredient?.digitalSourceType, .screenCapture)
        XCTAssertTrue(provenance.timestampTrusted)
    }

    func testAParentThatWasNotVerifiedMakesTheVerdictInvalid() async throws {
        let cases: [(parent: String, error: String)] = [
            (#"{"title": "parent.mov"}"#, #"Parent ingredient "parent.mov" was not verified"#),
            (#"{"title": "parent.mov", "validation_status": "unknown"}"#, #"Parent ingredient "parent.mov" was not verified"#),
            (#"{"validation_status": "pending"}"#, "Parent ingredient was not verified"),
        ]
        for (parent, expectedError) in cases {
            StubURLProtocol.handler = { _, _ in
                (200, Data(#"{"valid": true, "errors": [], "parent_ingredient": \#(parent)}"#.utf8))
            }
            let result = try await verifier().verify(
                manifestStore: Self.manifestStore(32),
                contentHash: String(repeating: "a", count: 64),
                exclusionRanges: []
            )
            guard case .invalid(let errors, let provenance) = result else {
                XCTFail("expected .invalid for parent \(parent), got \(result)")
                continue
            }
            XCTAssertEqual(errors, [expectedError])
            XCTAssertEqual(provenance.parentIngredient?.validationStatus, .unknown)
        }
    }

    func testASourceTypeTheKitDoesNotListIsLeftOut() async throws {
        let signed = try await sign("in.mov", jumbf: Self.manifestStore(64))
        StubURLProtocol.handler = { _, _ in
            (200, Data(#"{"valid":true,"errors":[],"creator":"arkavo:x","digital_source_type":"trainedAlgorithmicData"}"#.utf8))
        }

        let result = try await verifier().verify(signed)

        XCTAssertEqual(result, .valid(C2PAProvenance(creator: "arkavo:x")))
    }

    func testAnInvalidResponseCarriesTheErrors() async throws {
        let signed = try await sign("in.mov", jumbf: Self.manifestStore(64))
        StubURLProtocol.handler = { _, _ in
            (200, Data(#"{"valid":false,"errors":["Hash mismatch: expected aa, got bb"],"creator":"arkavo:x"}"#.utf8))
        }

        let result = try await verifier().verify(signed)

        XCTAssertEqual(result, .invalid(
            errors: ["Hash mismatch: expected aa, got bb"],
            provenance: C2PAProvenance(creator: "arkavo:x")
        ))
    }

    func testAnUnparseableSigningTimeKeepsItsText() async throws {
        let signed = try await sign("in.mov", jumbf: Self.manifestStore(64))
        StubURLProtocol.handler = { _, _ in
            (200, Data(#"{"valid":true,"errors":[],"signed_at":"sometime"}"#.utf8))
        }

        guard case .valid(let provenance) = try await verifier().verify(signed) else { return XCTFail("expected .valid") }
        XCTAssertNil(provenance.signedAt)
        XCTAssertEqual(provenance.signedAtText, "sometime")
    }

    func testServerErrorsThrowC2PAVerifierErrorWithoutLeakingRawBody() async throws {
        let signed = try await sign("in.mov", jumbf: Self.manifestStore(64))

        StubURLProtocol.handler = { _, _ in (500, Data(#"{"error":"boom"}"#.utf8)) }
        do {
            _ = try await verifier().verify(signed)
            XCTFail("expected server error")
        } catch C2PAVerifierError.server(let status, let message) {
            XCTAssertEqual(status, 500)
            XCTAssertEqual(message, "boom")
        }

        StubURLProtocol.handler = { _, _ in (502, Data("SENSITIVE_RAW_UPSTREAM_BODY".utf8)) }
        do {
            _ = try await verifier().verify(signed)
            XCTFail("expected server error")
        } catch C2PAVerifierError.server(let status, let message) {
            XCTAssertEqual(status, 502)
            XCTAssertFalse(message.contains("SENSITIVE_RAW_UPSTREAM_BODY"))
        }

        StubURLProtocol.handler = { _, _ in (200, Data("not json".utf8)) }
        do {
            _ = try await verifier().verify(signed)
            XCTFail("expected invalidResponse")
        } catch C2PAVerifierError.invalidResponse {
        }
    }

    // MARK: - Transport & Privacy Hardening

    func testDefaultSessionEnforcesEphemeralTLS13NoCookiesAndRefusesRedirects() {
        let defaultVerifier = C2PAVerifier()
        XCTAssertTrue(defaultVerifier.session === C2PAVerifier.defaultSession)
        let config = C2PAVerifier.defaultSession.configuration
        XCTAssertEqual(config.tlsMinimumSupportedProtocolVersion, .TLSv13)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)

        let delegate = C2PAVerifier.defaultSession.delegate as? URLSessionTaskDelegate
        XCTAssertNotNil(delegate)
        let dummyTask = C2PAVerifier.defaultSession.dataTask(with: URL(string: "https://signer.test/c2pa/v1/validate")!)
        for status in [301, 302, 307, 308] {
            let redirectResponse = HTTPURLResponse(
                url: URL(string: "https://signer.test/c2pa/v1/validate")!,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Location": "https://evil.test/steal"]
            )!
            let redirectRequest = URLRequest(url: URL(string: "https://evil.test/steal")!)
            let redirectedTo = OSAllocatedUnfairLock<URLRequest?>(initialState: redirectRequest)
            delegate?.urlSession?(
                C2PAVerifier.defaultSession,
                task: dummyTask,
                willPerformHTTPRedirection: redirectResponse,
                newRequest: redirectRequest
            ) { result in
                redirectedTo.withLock { $0 = result }
            }
            XCTAssertNil(redirectedTo.withLock { $0 }, "HTTP \(status) redirect must be refused")
        }
    }

    func testVerifierRefusesHTTP3xxRedirectResponses() async throws {
        for status in [301, 302, 307, 308] {
            StubURLProtocol.responseHeaders = ["Location": "https://redirect.test/c2pa/v1/validate"]
            StubURLProtocol.handler = { _, _ in (status, Data()) }

            do {
                _ = try await verifier().verify(
                    manifestStore: Self.manifestStore(32),
                    contentHash: String(repeating: "a", count: 64),
                    exclusionRanges: []
                )
                XCTFail("expected redirectRefused for HTTP \(status)")
            } catch C2PAVerifierError.redirectRefused(let code) {
                XCTAssertEqual(code, status)
            }
        }
    }

    func testVerifierRefusesNonHTTPSURLsExceptLoopback() async throws {
        let called = OSAllocatedUnfairLock(initialState: false)
        let transport: C2PAVerifier.Transport = { request in
            called.withLock { $0 = true }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Self.validBody, response)
        }

        for insecure in ["http://signer.test", "http://platform.arkavo.net", "ftp://signer.test"] {
            let v = C2PAVerifier(serverURL: URL(string: insecure)!, transport: transport)
            do {
                _ = try await v.verify(
                    manifestStore: Self.manifestStore(32),
                    contentHash: String(repeating: "a", count: 64),
                    exclusionRanges: []
                )
                XCTFail("expected insecureServerURL for \(insecure)")
            } catch C2PAVerifierError.insecureServerURL {
            }
        }
        XCTAssertFalse(called.withLock { $0 })

        for loopback in ["http://127.0.0.1:8080", "http://localhost:8080", "http://[::1]:8080"] {
            let v = C2PAVerifier(serverURL: URL(string: loopback)!, transport: transport)
            guard case .valid = try await v.verify(
                manifestStore: Self.manifestStore(32),
                contentHash: String(repeating: "a", count: 64),
                exclusionRanges: []
            ) else {
                return XCTFail("expected loopback \(loopback) to be allowed")
            }
        }
        XCTAssertTrue(called.withLock { $0 })
    }

    // MARK: - Helpers

    private func verifier() -> C2PAVerifier {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return C2PAVerifier(serverURL: URL(string: "https://signer.test")!, session: URLSession(configuration: configuration))
    }

    private func assertInvalidWithoutARequest(
        _ bytes: Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let url = try write("altered-\(UUID().uuidString).mov", Data(bytes))
        let result = try await verifier().verify(url)
        guard case .invalid(let errors, _) = result else {
            return XCTFail("expected .invalid, got \(result)", file: file, line: line)
        }
        XCTAssertFalse(errors.isEmpty, file: file, line: line)
        XCTAssertTrue(requests.isEmpty, "decided locally, without a network call", file: file, line: line)
    }

    private func sign(_ name: String, jumbf: Data, reservation: Int? = nil) async throws -> URL {
        let input = try write(name, makeMovie(payloadSize: 300, moovFirst: false).bytes)
        let output = directory.appendingPathComponent("signed-\(name)")
        let size = reservation ?? C2PAManifestBox.headerSize + jumbf.count
        _ = try await C2PAServerSigner(reservation: size) { _ in jumbf }
            .sign(inputFile: input, outputFile: output, metadata: metadata())
        return output
    }

    private func write(_ name: String, _ data: Data) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func metadata() -> C2PASigningMetadata {
        C2PASigningMetadata(title: "Test", creator: "tester", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func contentHash(of request: (URLRequest, Data?)) throws -> String? {
        let json = try JSONSerialization.jsonObject(with: XCTUnwrap(request.1)) as? [String: Any]
        return json?["content_hash"] as? String
    }

    private func mdatPayloadRange(_ data: Data) -> Range<Int>? {
        var offset = 0
        while offset + 8 <= data.count {
            let size = Int(data.subdata(in: offset..<offset + 4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            let type = String(decoding: data.subdata(in: offset + 4..<offset + 8), as: UTF8.self)
            if type == "mdat" { return offset + 8..<offset + size }
            guard size >= 8 else { return nil }
            offset += size
        }
        return nil
    }

    private static func manifestBoxRange(in data: Data) -> Range<Int>? {
        let ftypSize = Int(data.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        let size = Int(data.subdata(in: ftypSize..<ftypSize + 4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard String(decoding: data.subdata(in: ftypSize + 4..<ftypSize + 8), as: UTF8.self) == "uuid" else { return nil }
        return ftypSize..<ftypSize + size
    }

    private static func sha256Hex(_ data: Data, excluding range: Range<Int>) -> String {
        var hasher = SHA256()
        hasher.update(data: data.prefix(range.lowerBound))
        hasher.update(data: data.dropFirst(range.upperBound))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func manifestStore(_ payload: Int) -> Data {
        box("jumb", Data((0..<payload).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
    }

    private static let validBody = Data(#"""
    {"valid":true,"errors":[],"creator":"arkavo:0715eaff",
     "provenance_chain":[{"action":"created","actor":"arkavo:0715eaff","timestamp":"2026-10-25T17:30:00Z","software":"Arkavo Creator 1.1"}],
     "ai_generated":false,"digital_source_type":"screenCapture","signed_at":"2026-10-25T17:30:01+00:00"}
    """#.utf8)

    /// `validBody` with the server's `applied_options` confirmation
    private static func validBody(appliedOptions: [String: Any]) -> Data {
        var body = try! JSONSerialization.jsonObject(with: validBody) as! [String: Any]
        body["applied_options"] = appliedOptions
        return try! JSONSerialization.data(withJSONObject: body)
    }
}

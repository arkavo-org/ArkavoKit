import ArkavoC2PAVerify
import Foundation
import os
import XCTest

/// `/c2pa/v1/validate` bodies captured from arks 0.15.0 (tag 0.15.0, 6a27845), run in process against the fixtures in
/// arkavo-rs `validate_contract_tests`: a test CA, no TSA, sha256. Each must decode to the verdict agreed for #185.
final class C2PAArksContractSampleTests: XCTestCase {
    private static let manifestStore: Data = {
        let payload = Data(repeating: 0x42, count: 24)
        var store = Data()
        withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian) { store.append(contentsOf: $0) }
        store.append(contentsOf: Array("jumb".utf8))
        store.append(payload)
        return store
    }()

    private static let hash = String(repeating: "ab", count: 32)
    private static let signer = #"{"subject":"C=US,O=Arkavo Test,CN=C2PA Test Signer","issuer":"C=US,O=Arkavo Test CA,CN=Test CA","serial":"2c:30:8f:09:9f:08:3a:3a:7c:cf:b9:9d:5f:5f:2f:fe:3b:6c:db:07","not_before":"1975-01-01T00:00:00Z","not_after":"4096-01-01T00:00:00Z"}"#
    private static let openedChain = #"[{"action":"opened","actor":"","timestamp":null,"software":null}]"#
    private static let createdChain = #"[{"action":"created","actor":"","timestamp":null,"software":null}]"#

    private func verifier(status: Int = 200, _ body: String) -> C2PAVerifier {
        C2PAVerifier(serverURL: URL(string: "https://verifier.test")!) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    private func dataHash(_ body: String, status: Int = 200,
                          options: C2PAVerificationOptions? = nil) async throws -> C2PAVerification {
        try await verifier(status: status, body).verify(
            manifestStore: Self.manifestStore, contentHash: Self.hash,
            exclusionRanges: [C2PAExclusionRange(start: 8, end: 32)], options: options)
    }

    private func collection(_ body: String, zip: String? = nil) async throws -> C2PAVerification {
        try await verifier(body).verify(
            manifestStore: Self.manifestStore,
            collectionHashes: [C2PACollectionHashEntry(uri: "0.payload", hash: Self.hash)],
            zipCentralDirectoryHash: zip)
    }

    private func invalidErrors(_ result: C2PAVerification, file: StaticString = #filePath,
                               line: UInt = #line) -> [String] {
        guard case .invalid(let errors, _) = result else {
            XCTFail("expected .invalid, got \(result)", file: file, line: line)
            return []
        }
        return errors
    }

    // 1. signer + timestamp_trusted + applied_options, trust_anchors sent
    func testSignerTimestampAndConfirmedOptions() async throws {
        let body = #"{"valid":true,"errors":[],"creator":"test@example.com","provenance_chain":[{"action":"created","actor":"test@example.com","timestamp":"2025-10-26T12:00:00Z","software":"Arkavo Test Suite"}],"ai_generated":false,"digital_source_type":"digitalCapture","signer":"# + Self.signer + #","timestamp_trusted":false,"applied_options":{"trust_anchors":true}}"#
        let result = try await dataHash(body, options: C2PAVerificationOptions(trustAnchorsPEM: "-----BEGIN CERTIFICATE-----\nAA==\n-----END CERTIFICATE-----\n"))
        guard case .valid(let provenance) = result else { return XCTFail("expected .valid, got \(result)") }
        XCTAssertEqual(provenance.creator, "test@example.com")
        XCTAssertEqual(provenance.signer?.subject, "C=US,O=Arkavo Test,CN=C2PA Test Signer")
        XCTAssertEqual(provenance.signer?.commonName, "C2PA Test Signer")
        XCTAssertEqual(provenance.signer?.issuerCommonName, "Test CA")
        XCTAssertFalse(provenance.timestampTrusted)
        XCTAssertNil(provenance.parentIngredient)
        XCTAssertEqual(provenance.actions.first?.software, "Arkavo Test Suite")
    }

    // 2. the same request with response_format "crjson": the wrapped form
    func testWrappedCRJSONWithConfirmedOptions() async throws {
        let body = #"{"crjson":{"@context":{"@vocab":"https://contentcredentials.org/crjson/"},"manifests":[{"label":"urn:c2pa:test","validationResults":{"success":[{"code":"assertion.dataHash.match","explanation":"hash matched the caller's hash (arks)"}],"informational":[{"code":"signingCredential.ocsp.skipped"}],"failure":[]}}],"jsonGenerator":{"name":"c2pa-rs","version":"0.91.7"}},"applied_options":{"trust_anchors":true}}"#
        let crjson = try await verifier(body).verifyCRJSON(
            manifestStore: Self.manifestStore, contentHash: Self.hash,
            exclusionRanges: [C2PAExclusionRange(start: 8, end: 32)],
            options: C2PAVerificationOptions(trustAnchorsPEM: "-----BEGIN CERTIFICATE-----\nAA==\n-----END CERTIFICATE-----\n"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: crjson) as? [String: Any])
        XCTAssertNotNil(json["manifests"])
        XCTAssertNil(json["applied_options"])
    }

    // 3. valid parent
    func testValidParent() async throws {
        let body = #"{"valid":true,"errors":[],"provenance_chain":"# + Self.openedChain + #","signer":"# + Self.signer + #","parent_ingredient":{"title":"recording.tdf","validation_status":"valid","digital_source_type":"digitalCapture"},"timestamp_trusted":false}"#
        guard case .valid(let provenance) = try await dataHash(body) else { return XCTFail("expected .valid") }
        XCTAssertEqual(provenance.parentIngredient?.validationStatus, .valid)
        XCTAssertEqual(provenance.parentIngredient?.title, "recording.tdf")
    }

    // 4. invalid parent that fails only at read time: arks also makes `valid` false
    func testParentThatFailsAtReadTime() async throws {
        let body = #"{"valid":false,"errors":["C2PA validation: signingCredential.untrusted"],"provenance_chain":"# + Self.openedChain + #","signer":"# + Self.signer + #","parent_ingredient":{"title":"recording.tdf","validation_status":"invalid","errors":["signingCredential.untrusted"],"digital_source_type":"digitalCapture"},"timestamp_trusted":false}"#
        let result = try await dataHash(body)
        XCTAssertEqual(invalidErrors(result),
                       ["C2PA validation: signingCredential.untrusted", "signingCredential.untrusted"])
    }

    // 5. invalid parent whose failure its signer recorded: arks keeps `valid` true, the client still refuses it
    func testParentWhoseFailureIsRecordedInTheIngredient() async throws {
        let body = #"{"valid":true,"errors":[],"provenance_chain":"# + Self.openedChain + #","signer":"# + Self.signer + #","parent_ingredient":{"title":"recording.tdf","validation_status":"invalid","errors":["signingCredential.untrusted"],"digital_source_type":"digitalCapture"},"timestamp_trusted":false}"#
        let result = try await dataHash(body)
        XCTAssertEqual(invalidErrors(result), ["signingCredential.untrusted"])
    }

    // 6. unknown parent: no manifest of its own
    func testUnknownParent() async throws {
        let body = #"{"valid":true,"errors":[],"provenance_chain":"# + Self.openedChain + #","signer":"# + Self.signer + #","parent_ingredient":{"title":"recording.tdf","validation_status":"unknown"},"timestamp_trusted":false}"#
        let result = try await dataHash(body)
        XCTAssertEqual(invalidErrors(result), [#"Parent ingredient "recording.tdf" was not verified"#])
    }

    // 7a–d. collection hashes and the ZIP central directory hash
    func testZipCentralDirectoryHashMatch() async throws {
        let body = #"{"valid":true,"errors":[],"provenance_chain":"# + Self.createdChain + #","ai_generated":false,"digital_source_type":"digitalCapture","signer":"# + Self.signer + #","timestamp_trusted":false}"#
        guard case .valid(let provenance) = try await collection(body, zip: String(repeating: "cd", count: 32)) else {
            return XCTFail("expected .valid")
        }
        XCTAssertEqual(provenance.signer?.commonName, "C2PA Test Signer")
    }

    func testZipCentralDirectoryHashMismatch() async throws {
        let body = #"{"valid":false,"errors":["ZIP central directory hash mismatch"],"provenance_chain":"# + Self.createdChain + #","signer":"# + Self.signer + #","timestamp_trusted":false}"#
        let result = try await collection(body, zip: String(repeating: "cd", count: 32))
        XCTAssertEqual(invalidErrors(result), ["ZIP central directory hash mismatch"])
    }

    func testZipCentralDirectoryHashRequired() async throws {
        let body = #"{"valid":false,"errors":["zip central directory hash required"],"provenance_chain":"# + Self.createdChain + #","signer":"# + Self.signer + #","timestamp_trusted":false}"#
        let result = try await collection(body)
        XCTAssertEqual(invalidErrors(result), ["zip central directory hash required"])
    }

    func testCollectionRequestAgainstADataHashManifest() async throws {
        let body = #"{"valid":false,"errors":["C2PA validation: assertion.dataHash.mismatch","C2PA validation: assertion.dataHash.mismatch","Collection hash assertion missing"],"creator":"test@example.com","provenance_chain":[{"action":"created","actor":"test@example.com","timestamp":"2025-10-26T12:00:00Z","software":"Arkavo Test Suite"}],"ai_generated":false,"digital_source_type":"digitalCapture","signer":"# + Self.signer + #","timestamp_trusted":false}"#
        let result = try await collection(body)
        XCTAssertTrue(invalidErrors(result).contains("Collection hash assertion missing"))
    }

    // 8. content_hash against a collection manifest: a 400 with the reason
    func testContentHashAgainstACollectionManifestIsA400() async throws {
        do {
            _ = try await dataHash(#"{"error":"the manifest binds a collection hash; send collection_hashes"}"#,
                                   status: 400)
            XCTFail("expected a server error")
        } catch let error as C2PAVerifierError {
            XCTAssertEqual(error, .server(statusCode: 400,
                                          message: "the manifest binds a collection hash; send collection_hashes"))
        }
    }
}

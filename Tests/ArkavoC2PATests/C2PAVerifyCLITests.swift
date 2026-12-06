import os
import XCTest
@testable import ArkavoC2PA
@testable import C2PAVerifyCLI

final class C2PAVerifyCLITests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("C2PAVerifyCLITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Argument Parsing & RFC 3339

    func testParsesAllConformanceInputsAndOptions() throws {
        let options = try C2PAVerifyOptions(arguments: [
            "/tmp/asset.mov",
            "--trust-anchors", "/tmp/c2pa.pem",
            "--tsa-anchors", "/tmp/tsa.pem",
            "--validation-time", "2026-10-25T17:30:00.123+00:00",
            "--server", "https://arks.test",
            "--out", "/tmp/result.crjson.json",
        ])

        XCTAssertEqual(options.asset.path, "/tmp/asset.mov")
        XCTAssertEqual(options.trustAnchors?.path, "/tmp/c2pa.pem")
        XCTAssertEqual(options.tsaAnchors?.path, "/tmp/tsa.pem")
        XCTAssertEqual(options.validationTime, "2026-10-25T17:30:00.123+00:00")
        XCTAssertEqual(options.serverURL.absoluteString, "https://arks.test")
        XCTAssertEqual(options.out?.path, "/tmp/result.crjson.json")
    }

    func testRFC3339OffsetsGiveTheSameInstant() throws {
        let utc = try XCTUnwrap(C2PAVerifier.parseRFC3339("2026-10-25T17:30:00Z"))
        for sameInstant in [
            "2026-10-25T23:00:00+05:30",
            "2026-10-25T13:30:00-04:00",
            "2026-10-26T12:30:00+19:00",  // beyond TimeZone(secondsFromGMT:)'s ±18 h
            "2026-10-24T17:31:00-23:59",
            "2026-10-25T17:30:00.000+00:00",
        ] {
            XCTAssertEqual(C2PAVerifier.parseRFC3339(sameInstant), utc, sameInstant)
        }
        XCTAssertEqual(
            C2PAVerifier.parseRFC3339("2026-10-25T17:30:00.250Z")?.timeIntervalSince(utc) ?? 0, 0.25, accuracy: 1e-6
        )
    }

    func testRFC3339ValidationAcceptsValidAndRejectsInvalidTimestamps() {
        for valid in [
            "2026-10-25T17:30:00Z",
            "2026-10-25t17:30:00z",
            "2026-10-25T17:30:00.500Z",
            "2026-10-25T17:30:00+05:30",
            "2026-10-25T17:30:00-04:00",
            "2024-02-29T12:00:00Z",
        ] {
            XCTAssertTrue(C2PAVerifier.isValidRFC3339(valid), "expected valid RFC 3339: \(valid)")
        }

        for invalid in [
            "",
            "2026-10-25",
            "2026-10-25T17:30:00",
            "2026-10-25 17:30:00Z",
            "2026-02-30T00:00:00Z",
            "2026-13-01T00:00:00Z",
            "2026-10-25T24:00:00Z",
            "2026-10-25T17:30:00+25:00",
            "2026-10-25T17:30:00.Z",
            "not-a-timestamp",
        ] {
            XCTAssertFalse(C2PAVerifier.isValidRFC3339(invalid), "expected invalid RFC 3339: \(invalid)")
            XCTAssertThrowsError(try C2PAVerifyOptions(arguments: ["asset.mov", "--validation-time", invalid]))
        }
    }

    func testRejectsMissingAssetUnknownFlagsAndBadServerURL() {
        XCTAssertThrowsError(try C2PAVerifyOptions(arguments: []))
        XCTAssertThrowsError(try C2PAVerifyOptions(arguments: ["a.mov", "b.mov"]))
        XCTAssertThrowsError(try C2PAVerifyOptions(arguments: ["a.mov", "--unknown"]))
        XCTAssertThrowsError(try C2PAVerifyOptions(arguments: ["a.mov", "--trust-anchors"]))
        XCTAssertThrowsError(try C2PAVerifyOptions(arguments: ["a.mov", "--server", "ftp://bad"]))
    }

    // MARK: - Harness Execution & crJSON Output

    func testHarnessDrivesVerifierAndWritesCRJSONToStdout() async throws {
        let signed = try await makeSignedAsset()
        let trustPEM = "-----BEGIN CERTIFICATE-----\nTEST-C2PA-ROOT\n-----END CERTIFICATE-----\n"
        let tsaPEM = "-----BEGIN CERTIFICATE-----\nTEST-TSA-ROOT\n-----END CERTIFICATE-----\n"
        let trustFile = try write("trust.pem", Data(trustPEM.utf8))
        let tsaFile = try write("tsa.pem", Data(tsaPEM.utf8))

        let capturedBody = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let result = await C2PAVerifyCLI.run(
            arguments: [
                signed.path,
                "--trust-anchors", trustFile.path,
                "--tsa-anchors", tsaFile.path,
                "--validation-time", "2026-10-25T17:30:00Z",
                "--server", "https://arks.test",
            ],
            transport: { request in
                capturedBody.withLock { $0 = request.httpBody }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Self.confirmedEnvelope, response)
            }
        )

        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertTrue(result.stderr.isEmpty)

        let reqJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(capturedBody.withLock { $0 })) as? [String: Any])
        XCTAssertEqual(reqJSON["response_format"] as? String, "crjson")
        XCTAssertEqual(reqJSON["trust_anchors"] as? String, trustPEM)
        XCTAssertEqual(reqJSON["tsa_trust_anchors"] as? String, tsaPEM)
        XCTAssertEqual(reqJSON["validation_time"] as? String, "2026-10-25T17:30:00Z")
        XCTAssertNotNil(reqJSON["manifest"] as? String)
        XCTAssertNotNil(reqJSON["content_hash"] as? String)

        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let manifests = try XCTUnwrap(outJSON["manifests"] as? [[String: Any]])
        XCTAssertEqual(manifests.count, 1)
    }

    /// A server that doesn't confirm the options (today's arks) gives no crJSON at all.
    func testHarnessFailsWhenTheServerDoesNotConfirmTheOptions() async throws {
        let signed = try await makeSignedAsset()
        let trustFile = try write("trust.pem", Data("TRUST".utf8))
        let outFile = directory.appendingPathComponent("unconfirmed.crjson.json")

        let result = await C2PAVerifyCLI.run(
            arguments: [
                signed.path,
                "--trust-anchors", trustFile.path,
                "--validation-time", "2026-10-25T17:30:00Z",
                "--server", "https://arks.test",
                "--out", outFile.path,
            ],
            transport: { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Self.sampleCRJSON, response)
            }
        )

        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertTrue(result.stderr.contains("trust_anchors, validation_time"), result.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outFile.path))
    }

    func testHarnessWritesCRJSONEnvelopeToOutFile() async throws {
        let signed = try await makeSignedAsset()
        let outFile = directory.appendingPathComponent("output.crjson.json")
        let envelope = Data(#"{"valid":true,"errors":[],"crjson":{"@context":{"@vocab":"https://c2pa.org/crjson"},"manifests":[{"label":"urn:c2pa:test"}]}}"#.utf8)

        let result = await C2PAVerifyCLI.run(
            arguments: [signed.path, "--server", "https://arks.test", "--out", outFile.path],
            transport: { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (envelope, response)
            }
        )

        XCTAssertEqual(result.exitCode, 0, result.stderr)
        XCTAssertTrue(result.stdout.isEmpty)
        let written = try Data(contentsOf: outFile)
        let outJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: written) as? [String: Any])
        XCTAssertNotNil(outJSON["manifests"] as? [[String: Any]])
    }

    func testHarnessExitsNonZeroForUnsignedAssetAndInvalidArgs() async throws {
        let unsigned = try write("unsigned.mov", makeMovie(payloadSize: 120, moovFirst: false).bytes)
        let transportCalled = OSAllocatedUnfairLock(initialState: false)
        let transport: C2PAVerifier.Transport = { request in
            transportCalled.withLock { $0 = true }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Self.sampleCRJSON, response)
        }

        let noManifest = await C2PAVerifyCLI.run(
            arguments: [unsigned.path, "--server", "https://arks.test"],
            transport: transport
        )
        XCTAssertEqual(noManifest.exitCode, 1)
        XCTAssertFalse(transportCalled.withLock { $0 })

        let badTime = await C2PAVerifyCLI.run(
            arguments: [unsigned.path, "--validation-time", "yesterday"],
            transport: transport
        )
        XCTAssertEqual(badTime.exitCode, 2)
        XCTAssertFalse(transportCalled.withLock { $0 })

        let help = await C2PAVerifyCLI.run(arguments: ["--help"], transport: transport)
        XCTAssertEqual(help.exitCode, 0)
        XCTAssertTrue(String(decoding: help.stdout, as: UTF8.self).contains("c2pa-verify"))
    }

    func testCLISourceDoesNotShellOutToC2PATool() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let cliFile = packageRoot.appendingPathComponent("Sources/C2PAVerifyCLI/C2PAVerifyCLI.swift")
        let source = try String(contentsOf: cliFile, encoding: .utf8)
        XCTAssertFalse(source.contains("Process("))
    }

    // MARK: - Helpers

    private func makeSignedAsset() async throws -> URL {
        let input = try write("in.mov", makeMovie(payloadSize: 120, moovFirst: false).bytes)
        let output = directory.appendingPathComponent("signed.mov")
        let jumbf = box("jumb", Data(repeating: 0x33, count: 64))
        _ = try await C2PAServerSigner(reservation: C2PAManifestBox.headerSize + jumbf.count) { _ in jumbf }
            .sign(
                inputFile: input,
                outputFile: output,
                metadata: C2PASigningMetadata(title: "Test", creator: "tester", timestamp: Date(timeIntervalSince1970: 1_800_000_000))
            )
        return output
    }

    private func write(_ name: String, _ data: Data) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// The wrapped form arks returns when the request carries options, confirming them
    private static var confirmedEnvelope: Data {
        let crjson = try! JSONSerialization.jsonObject(with: sampleCRJSON)
        return try! JSONSerialization.data(withJSONObject: [
            "crjson": crjson,
            "applied_options": [
                "trust_anchors": true,
                "tsa_trust_anchors": true,
                "validation_time": "2026-10-25T17:30:00.000Z",
            ],
        ])
    }

    private static let sampleCRJSON = Data(#"""
    {
      "@context": { "@vocab": "https://c2pa.org/crjson" },
      "jsonGenerator": { "name": "arkavo-rs", "version": "1.0.0" },
      "manifests": [
        {
          "label": "urn:c2pa:test-manifest",
          "validationResults": {
            "success": [{ "code": "claimSignature.validated" }],
            "informational": [],
            "failure": []
          }
        }
      ]
    }
    """#.utf8)
}

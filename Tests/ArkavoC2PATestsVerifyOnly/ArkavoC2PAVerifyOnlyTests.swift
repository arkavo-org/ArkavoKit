import ArkavoC2PAVerify
import Foundation
import os
import XCTest

/// Verifies that `ArkavoC2PAVerify` builds and runs completely independently of
/// `ArkavoC2PA` (no signing types, no token-sending code, and no logging/print calls).
final class ArkavoC2PAVerifyOnlyTests: XCTestCase {
    func testVerifyOnlyProductExposesPublicVerifierAndReadOnlyTypes() async throws {
        let capturedRequest = OSAllocatedUnfairLock<URLRequest?>(initialState: nil)
        let verifier = C2PAVerifier(
            serverURL: URL(string: "https://verifier.test")!,
            transport: { request in
                capturedRequest.withLock { $0 = request }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                let body = Data(#"""
                {
                  "valid": true,
                  "errors": [],
                  "creator": "arkavo:viewer-test",
                  "signer": {
                    "subject": "CN=Arkavo Creator Signer",
                    "issuer": "CN=Arkavo C2PA Root CA"
                  },
                  "parent_ingredient": {
                    "title": "parent.mov",
                    "validation_status": "valid",
                    "digital_source_type": "digitalCapture"
                  },
                  "timestamp_trusted": true
                }
                """#.utf8)
                return (body, response)
            }
        )

        let payload = Data(repeating: 0x22, count: 16)
        var jumbf = Data()
        withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian) { jumbf.append(contentsOf: $0) }
        jumbf.append(contentsOf: Array("jumb".utf8))
        jumbf.append(payload)

        XCTAssertTrue(C2PAManifestBox.isManifestStore(jumbf))

        let verdict = try await verifier.verify(
            manifestStore: jumbf,
            collectionHashes: [
                C2PACollectionHashEntry(uri: "0.manifest.json", hash: String(repeating: "a", count: 64), algorithm: "sha256"),
                C2PACollectionHashEntry(uri: "0.payload", hash: String(repeating: "b", count: 64)),
            ]
        )

        guard case .valid(let provenance) = verdict else {
            return XCTFail("expected .valid, got \(verdict)")
        }
        XCTAssertEqual(provenance.creator, "arkavo:viewer-test")
        XCTAssertEqual(provenance.signer, C2PASignerIdentity(subject: "CN=Arkavo Creator Signer", issuer: "CN=Arkavo C2PA Root CA"))
        XCTAssertEqual(provenance.parentIngredient?.validationStatus, .valid)
        XCTAssertEqual(provenance.parentIngredient?.digitalSourceType, .digitalCapture)
        XCTAssertTrue(provenance.timestampTrusted)

        let request = try XCTUnwrap(capturedRequest.withLock { $0 })
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Entity-Token"))
    }

    func testDefaultSessionIsEphemeralTLS13NoCookiesNoCache() {
        let config = C2PAVerifier.defaultSession.configuration
        XCTAssertEqual(config.tlsMinimumSupportedProtocolVersion, .TLSv13)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNotNil(C2PAVerifier.defaultSession.delegate)
    }

    func testVerifierSourcesContainNoPrintOrSigningReferences() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let verifyDir = packageRoot.appendingPathComponent("Sources/ArkavoC2PAVerify")
        let files = try FileManager.default.contentsOfDirectory(
            at: verifyDir,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)

        let forbiddenPatterns = [
            "print(",
            "debugPrint(",
            "NSLog(",
            "os_log(",
            "Logger(",
            "Authorization",
            "X-Entity-Token",
            "C2PASigningService",
            "C2PAServerSigner",
            "C2PASignRequest",
        ]

        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for pattern in forbiddenPatterns {
                XCTAssertFalse(
                    source.contains(pattern),
                    "\(file.lastPathComponent) must not contain '\(pattern)'"
                )
            }
        }
    }
}

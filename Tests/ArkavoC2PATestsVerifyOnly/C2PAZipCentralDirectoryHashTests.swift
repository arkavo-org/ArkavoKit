import ArkavoC2PAVerify
import Foundation
import os
import XCTest

/// `zip_central_directory_hash` on collection-hash verification.
final class C2PAZipCentralDirectoryHashTests: XCTestCase {
    private static let manifestStore: Data = {
        let payload = Data(repeating: 0x42, count: 24)
        var store = Data()
        withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian) { store.append(contentsOf: $0) }
        store.append(contentsOf: Array("jumb".utf8))
        store.append(payload)
        return store
    }()

    private func verifier(capturing body: OSAllocatedUnfairLock<Data?>) -> C2PAVerifier {
        C2PAVerifier(serverURL: URL(string: "https://verifier.test")!) { request in
            body.withLock { $0 = request.httpBody }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"valid":true,"errors":[]}"#.utf8), response)
        }
    }

    func testTheZipCentralDirectoryHashIsSentWithTheCollection() async throws {
        let body = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let result = try await verifier(capturing: body).verify(
            manifestStore: Self.manifestStore,
            collectionHashes: ["0.payload": String(repeating: "ab", count: 32)],
            zipCentralDirectoryHash: String(repeating: "cd", count: 32)
        )
        XCTAssertEqual(result, .valid(C2PAProvenance()))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body.withLock { $0 })) as? [String: Any])
        XCTAssertEqual(json["zip_central_directory_hash"] as? String, String(repeating: "cd", count: 32))
        XCTAssertNotNil(json["collection_hashes"])
        XCTAssertNil(json["content_hash"])
    }

    func testWithoutAZipCentralDirectoryHashTheFieldIsLeftOut() async throws {
        let body = OSAllocatedUnfairLock<Data?>(initialState: nil)
        _ = try await verifier(capturing: body).verify(
            manifestStore: Self.manifestStore,
            collectionHashes: [C2PACollectionHashEntry(uri: "0.payload", hash: String(repeating: "ab", count: 32))]
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body.withLock { $0 })) as? [String: Any])
        XCTAssertNil(json["zip_central_directory_hash"])
    }

    func testCRJSONSendsTheZipCentralDirectoryHash() async throws {
        let body = OSAllocatedUnfairLock<Data?>(initialState: nil)
        // The stub's answer isn't crJSON, so the call throws; only the request matters here.
        _ = try? await verifier(capturing: body).verifyCRJSON(
            manifestStore: Self.manifestStore,
            collectionHashes: [C2PACollectionHashEntry(uri: "0.payload", hash: String(repeating: "ab", count: 32))],
            zipCentralDirectoryHash: String(repeating: "cd", count: 32)
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body.withLock { $0 })) as? [String: Any])
        XCTAssertEqual(json["zip_central_directory_hash"] as? String, String(repeating: "cd", count: 32))
        XCTAssertEqual(json["response_format"] as? String, "crjson")
    }

    func testAnEmptyZipCentralDirectoryHashIsRefusedWithoutARequest() async throws {
        let body = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let result = try await verifier(capturing: body).verify(
            manifestStore: Self.manifestStore,
            collectionHashes: ["0.payload": String(repeating: "ab", count: 32)],
            zipCentralDirectoryHash: ""
        )
        guard case .invalid = result else { return XCTFail("expected .invalid, got \(result)") }
        XCTAssertNil(body.withLock { $0 })
    }
}

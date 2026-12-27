@testable import ArkavoPublishing
import XCTest
import ZIPFoundation

final class ProtectedArchiveReaderTests: XCTestCase {
    func testTheReaderExtractsTheManifest() throws {
        let manifest = Data(#"{"encryptionInformation":{"keyAccess":[{"type":"wrapped"}]},"meta":{"assetId":"a"}}"#.utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let archive = try Archive(url: url, accessMode: .create)
        try archive.addEntry(with: "manifest.json", type: .file, uncompressedSize: Int64(manifest.count),
                             provider: { position, size in manifest.subdata(in: Int(position) ..< Int(position) + size) })

        let parsed = try ProtectedArchiveReader.extractManifest(from: url)

        XCTAssertEqual((parsed["meta"] as? [String: Any])?["assetId"] as? String, "a")
    }

    func testInvalidTDFArchiveThrowsError() throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tdf")
        try Data("not a zip file".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        XCTAssertThrowsError(try ProtectedArchiveReader.extractManifest(from: tempFile)) { error in
            XCTAssertTrue(error is RecordingProtectionError, "Should throw RecordingProtectionError")
        }
    }
}

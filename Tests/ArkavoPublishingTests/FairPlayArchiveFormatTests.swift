@testable import ArkavoPublishing
import XCTest
import ZIPFoundation

/// Telling FairPlay archives with one key per component from every other `.tdf`.
final class FairPlayArchiveFormatTests: XCTestCase {
    private func base64JSON(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object))!.base64EncodedString()
    }

    /// A one-key manifest without `arkavo:components`: profile v1, or a TDF/HLS archive.
    private func manifest(encryptedMetadata: String? = nil, meta: [String: Any]? = nil) -> [String: Any] {
        var kao: [String: Any] = ["type": "wrapped", "url": "https://platform.arkavo.net", "wrappedKey": "d2s="]
        if let encryptedMetadata { kao["encryptedMetadata"] = encryptedMetadata }
        var manifest: [String: Any] = ["encryptionInformation": ["keyAccess": [kao], "policy": "e30="]]
        if let meta { manifest["meta"] = meta }
        return manifest
    }

    private func writeArchive(_ manifest: [String: Any]) throws -> URL {
        try writeArchive(manifestData: try JSONSerialization.data(withJSONObject: manifest))
    }

    private func writeArchive(manifestData data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tdf")
        let archive = try Archive(url: url, accessMode: .create)
        try archive.addEntry(with: "manifest.json", type: .file, uncompressedSize: Int64(data.count),
                             provider: { position, size in data.subdata(in: Int(position) ..< Int(position) + size) })
        return url
    }

    // MARK: - Manifest classification

    func testProfileV2ManifestIsFairPlay() {
        XCTAssertTrue(ProtectedArchiveReader.isFairPlayArchive(manifest: FairPlayV2Fixtures.manifest()))
        XCTAssertTrue(ProtectedArchiveReader.isFairPlayArchive(manifest: FairPlayV2Fixtures.manifest(components: [FairPlayV2Fixtures.video])),
                      "a recording without sound")
    }

    func testProfileV1FairPlayArchiveIsAnOlderFormat() {
        let v1 = manifest(encryptedMetadata: base64JSON(["type": "fmp4-fairplay", "assetId": "a"]))
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: v1), "one key for picture and sound")
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: FairPlayV2Fixtures.manifest(components: nil, keyAccessCount: 1)),
                       "a v1 policy with its classification")
    }

    func testLegacyMetaFMP4IsAnOlderFormat() {
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: manifest(meta: ["fmp4": ["assetId": "a"]])))
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: manifest(meta: ["fairplay": ["assetId": "a"]])))
    }

    func testHLSAndStandardArchivesAreNotFairPlay() {
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: manifest(meta: ["hls": ["assetId": "a", "segmentIVs": ["x"]]])),
                       "AES-CBC HLS archive")
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: manifest(meta: ["assetId": "a"])),
                       "standard single-payload archive")
    }

    func testAnHLSArchiveIsAnotherFormatNotUnreadable() throws {
        // schemaVersion 4.3.0 and an OpenTDF reference payload naming a playlist, under AES-128-CBC. That is not the
        // key envelope's GCM shape, so it stays replaceable.
        var hls = manifest(meta: ["hls": ["assetId": "a"]])
        hls["schemaVersion"] = "4.3.0"
        hls["payload"] = ["type": "reference", "url": "playlist.m3u8", "protocol": "zip", "isEncrypted": true]
        var info = try XCTUnwrap(hls["encryptionInformation"] as? [String: Any])
        info["method"] = ["algorithm": "AES-128-CBC", "iv": "AAAAAAAAAAAAAAAAAAAAAA=="]
        hls["encryptionInformation"] = info
        let hlsArchive = try writeArchive(hls)
        // The same shape under AES-256-GCM without the envelope marker is refused, never another format.
        info["method"] = ["algorithm": "AES-256-GCM", "iv": ""]
        hls["encryptionInformation"] = info
        let unmarkedEnvelope = try writeArchive(hls)
        defer { for url in [hlsArchive, unmarkedEnvelope] { try? FileManager.default.removeItem(at: url) } }
        XCTAssertEqual(try ProtectedArchiveReader.archiveFormat(at: hlsArchive), .other)
        XCTAssertThrowsError(try ProtectedArchiveReader.archiveFormat(at: unmarkedEnvelope)) { error in
            XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive)
        }
    }

    func testDeclaredProfileV2ThatFailsValidationIsUnreadable() throws {
        // `arkavo:components` declares profile v2; one key access for two components is not profile v2.
        let broken = FairPlayV2Fixtures.manifest(keyAccessCount: 1)
        XCTAssertNil(FairPlayArchive(manifest: broken))
        let url = try writeArchive(broken)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try ProtectedArchiveReader.archiveFormat(at: url)) { error in
            XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive)
        }
    }

    func testUndecodableOrForeignEncryptedMetadataIsNotFairPlay() {
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: manifest(encryptedMetadata: "%%%not-base64%%%")))
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: manifest(encryptedMetadata: base64JSON(["type": "hls"]))))
        XCTAssertFalse(ProtectedArchiveReader.isFairPlayArchive(manifest: [:]))
    }

    // MARK: - Archive classification

    func testArchiveFormatReadsTheArchive() throws {
        let fairPlay = try writeArchive(FairPlayV2Fixtures.manifest())
        let profileV1 = try writeArchive(manifest(encryptedMetadata: base64JSON(["type": "fmp4-fairplay", "assetId": "a"])))
        let standard = try writeArchive(manifest(meta: ["assetId": "a"]))
        defer {
            for url in [fairPlay, profileV1, standard] { try? FileManager.default.removeItem(at: url) }
        }
        XCTAssertEqual(try ProtectedArchiveReader.archiveFormat(at: fairPlay), .fairPlay)
        XCTAssertEqual(try ProtectedArchiveReader.archiveFormat(at: profileV1), .other, "another format, which may be replaced")
        XCTAssertEqual(try ProtectedArchiveReader.archiveFormat(at: standard), .other)
    }

    func testArchiveFormatThrowsWhenTheArchiveCannotBeRead() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tdf")
        XCTAssertThrowsError(try ProtectedArchiveReader.archiveFormat(at: missing), "unreadable is not 'other'")

        let garbage = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tdf")
        try Data("not a zip".utf8).write(to: garbage)
        defer { try? FileManager.default.removeItem(at: garbage) }
        XCTAssertThrowsError(try ProtectedArchiveReader.archiveFormat(at: garbage))
    }

    func testArchiveFormatReadsTheManifestBytesAsThePlayerDoes() throws {
        // A manifest that repeats a top-level key: JSONSerialization keeps one value and the dictionary
        // re-serializes cleanly, but ArkavoMediaKit refuses the bytes. A player reads the bytes, so the format is
        // read from the same bytes.
        let good = try FairPlayV2Fixtures.manifestData()
        let text = try XCTUnwrap(String(data: good, encoding: .utf8))
        XCTAssertTrue(text.hasPrefix("{"))
        let repeated = Data((#"{"meta":{"a":1},"meta":{"a":2},"# + text.dropFirst()).utf8)
        XCTAssertNotNil(FairPlayArchive(manifestData: good))
        XCTAssertNil(FairPlayArchive(manifestData: repeated), "the player's reading refuses it")
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: repeated) as? [String: Any])
        XCTAssertTrue(ProtectedArchiveReader.isFairPlayArchive(manifest: parsed), "the dictionary form alone cannot tell")

        let goodURL = try writeArchive(manifestData: good)
        let repeatedURL = try writeArchive(manifestData: repeated)
        defer { for url in [goodURL, repeatedURL] { try? FileManager.default.removeItem(at: url) } }
        XCTAssertEqual(try ProtectedArchiveReader.archiveFormat(at: goodURL), .fairPlay)
        XCTAssertThrowsError(try ProtectedArchiveReader.archiveFormat(at: repeatedURL), "ambiguous bytes must not become an overwrite candidate")
    }

    func testArchiveWhoseManifestIsNotJSONIsUnreadableNotAnotherFormat() throws {
        // Not JSON, and JSON that is not a dictionary: both unreadable, never offered for overwrite.
        for manifest in ["not json", "[1,2]", #""a string""#] {
            let url = try writeArchive(manifestData: Data(manifest.utf8))
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertThrowsError(try ProtectedArchiveReader.archiveFormat(at: url), manifest) { error in
                XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive, manifest)
            }
        }
    }
}

import ArkavoMediaKit
@testable import ArkavoPublishing
import CryptoKit
import XCTest
import ZIPFoundation

/// Reading a FairPlay archive's manifest: its components, the key identifiers a player requests (the ones
/// ArkavoMediaKit's delegate answers) and the shapes that are no FairPlay archive.
final class FairPlayArchiveTests: XCTestCase {
    private typealias F = FairPlayV2Fixtures
    private let uuid = FairPlayV2Fixtures.policyUUID

    /// An envelope manifest (one KAO for both components) whose OpenTDF payload reference names `payloadURL`.
    private func envelopeManifest(payloadURL: Any = "0.payload") throws -> [String: Any] {
        var root = F.manifest(keyAccessCount: 1)
        var info = root["encryptionInformation"] as! [String: Any]
        var policy = try JSONSerialization.jsonObject(with: Data(base64Encoded: info["policy"] as! String)!) as! [String: Any]
        policy["arkavo:fpsProfile"] = "urn:arkavo:fairplay:key-envelope:1"
        info["policy"] = try JSONSerialization.data(withJSONObject: policy).base64EncodedString()
        info["method"] = ["algorithm": "AES-256-GCM"]
        root["encryptionInformation"] = info
        root["schemaVersion"] = "4.3.0"
        root["payload"] = ["type": "reference", "url": payloadURL, "protocol": "zip", "isEncrypted": true]
        return root
    }

    func testEnvelopeUsesOneKAOAndNeverServesPayload() throws {
        var root = try envelopeManifest()
        let archive = try XCTUnwrap(FairPlayArchive(manifest: root))
        XCTAssertTrue(archive.isKeyEnvelope)
        XCTAssertEqual(archive.payloadEntryName, "0.payload")
        let entries = ["manifest.json", "0.payload", "master.m3u8", "video.m3u8", "video-init.mp4", "audio.m3u8", "audio-init.mp4"]
        let served = try archive.servedEntryNames(in: entries)
        XCTAssertFalse(served.contains("0.payload"))
        // The payload is read, and its absence refused, before the served set is chosen.
        XCTAssertEqual(try archive.servedEntryNames(in: entries.filter { $0 != "0.payload" }), served)
        XCTAssertThrowsError(try archive.servedEntryNames(in: served + ["0.payload", "master.m3u8"]))
        root["schemaVersion"] = "unknown"
        XCTAssertNil(FairPlayArchive(manifest: root))
        let invalid = try JSONSerialization.data(withJSONObject: root)
        XCTAssertThrowsError(try ProtectedArchiveReader.validatedFairPlayArchive(invalid))
    }

    func testEnvelopePayloadIsTheEntryItsURLNames() throws {
        // OpenTDF's payload reference names the entry; `0.payload` is only the common choice.
        let renamed = try XCTUnwrap(FairPlayArchive(manifest: envelopeManifest(payloadURL: "payload.bin")))
        XCTAssertEqual(renamed.payloadEntryName, "payload.bin")
        let entries = ["manifest.json", "payload.bin", "master.m3u8", "video.m3u8", "video-init.mp4", "audio.m3u8", "audio-init.mp4"]
        XCTAssertFalse(try renamed.servedEntryNames(in: entries).contains("payload.bin"))
        XCTAssertThrowsError(try renamed.servedEntryNames(in: entries + ["0.payload"])) { error in
            XCTAssertEqual(error as? FairPlayArchive.LayoutError, .unexpectedEntry("0.payload"))
        }
        // Not a root-level entry, or one that collides with the manifest or the media.
        let unusable: [Any] = ["", ".", "..", "dir/payload.bin", "../payload.bin", "manifest.json", "master.m3u8", "video-init.mp4", 7]
        for url in unusable {
            let manifest = try envelopeManifest(payloadURL: url)
            XCTAssertNil(FairPlayArchive(manifest: manifest), "\(url)")
            XCTAssertThrowsError(try ProtectedArchiveReader.validatedFairPlayArchive(
                JSONSerialization.data(withJSONObject: manifest)), "\(url)") { error in
                XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive, "\(url)")
            }
        }
    }

    func testArkavoMediaKitEnvelopeIsClassifiedEndToEnd() throws {
        // A disposable stand-in for a key server's ML-KEM-1024 key.
        let envelopeKey = try MLKEM1024.PrivateKey()
        let media = ["master.m3u8": Data("master".utf8), "video.m3u8": Data("video".utf8),
                     "video-init.mp4": Data([1, 2, 3]), "video-segment0.m4s": Data([4, 5, 6])]
        let package = try FairPlayKeyEnvelope.build(
            componentKeys: [FairPlayComponentKey(component: .video, key: Data(repeating: 7, count: 16))],
            iv: Data(repeating: 8, count: 16),
            policyJSON: Data(#"{"uuid":"\#(uuid)","body":{"dataAttributes":[],"dissem":[]}}"#.utf8),
            mediaFiles: media, kasURL: URL(string: F.kasURL)!, publicKey: envelopeKey.publicKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("envelope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func archive(manifest: Data, payload: (name: String, bytes: Data)?) throws -> URL {
            let url = directory.appendingPathComponent("\(UUID().uuidString).tdf")
            let zip = try Archive(url: url, accessMode: .create)
            var entries = media.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
            entries.insert(("manifest.json", manifest), at: 0)
            if let payload { entries.append((payload.name, payload.bytes)) }
            for (name, data) in entries {
                try zip.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                    data.subdata(in: Int(position) ..< Int(position) + size)
                }
            }
            return url
        }
        func assertInvalid(_ url: URL, _ message: String) {
            XCTAssertThrowsError(try ProtectedArchiveReader.archiveFormat(at: url), message) { error in
                XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive, message)
            }
        }

        let good = try archive(manifest: package.manifest, payload: ("0.payload", package.payload))
        XCTAssertEqual(try ProtectedArchiveReader.archiveFormat(at: good), .fairPlay)
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: package.manifest) as? [String: Any])
        let kao = try XCTUnwrap(((written["encryptionInformation"] as? [String: Any])?["keyAccess"] as? [[String: Any]])?.first)
        XCTAssertEqual(kao["type"] as? String, "mlkem-wrapped")
        // The archive ArkavoMediaKit writes reads post-quantum.
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: package.manifest), .postQuantum)

        /// `package.manifest` with its one key access object's `type` and `wrappedKey` replaced.
        func rekeyed(keyAccessType: String, wrappedKey: Data) throws -> Data {
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: package.manifest) as? [String: Any])
            var info = try XCTUnwrap(root["encryptionInformation"] as? [String: Any])
            var access = try XCTUnwrap(info["keyAccess"] as? [[String: Any]])
            access[0]["type"] = keyAccessType
            access[0]["wrappedKey"] = wrappedKey.base64EncodedString()
            info["keyAccess"] = access
            root["encryptionInformation"] = info
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        // An RSA-OAEP `wrapped` DEK (here 256 bytes, RSA-2048) is still a FairPlay archive,
        let legacy = try rekeyed(keyAccessType: "wrapped", wrappedKey: Data(repeating: 9, count: 256))
        let legacyArchive = try archive(manifest: legacy, payload: ("0.payload", package.payload))
        XCTAssertEqual(try ProtectedArchiveReader.archiveFormat(at: legacyArchive), .fairPlay, "a wrapped (RSA-OAEP) envelope")
        // but its key wrap is obsolete.
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: legacy), .obsolete)
        // An `mlkem-wrapped` DEK is the 1,638-byte MLKEMWrappedKey DER; another kind of key access is not an envelope.
        assertInvalid(try archive(manifest: rekeyed(keyAccessType: "mlkem-wrapped", wrappedKey: Data(repeating: 9, count: 256)),
                                  payload: ("0.payload", package.payload)), "mlkem-wrapped of the wrong length")
        assertInvalid(try archive(manifest: rekeyed(keyAccessType: "ec-wrapped", wrappedKey: Data(repeating: 9, count: 256)),
                                  payload: ("0.payload", package.payload)), "ec-wrapped")
        var tampered = package.payload
        tampered[tampered.count - 1] ^= 1
        assertInvalid(try archive(manifest: package.manifest, payload: ("0.payload", tampered)), "altered payload")
        assertInvalid(try archive(manifest: package.manifest, payload: nil), "missing payload")

        // OpenTDF's payload reference names the entry: a payload under another usable name is admitted.
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: package.manifest) as? [String: Any])
        var reference = try XCTUnwrap(manifest["payload"] as? [String: Any])
        reference["url"] = "payload.bin"
        manifest["payload"] = reference
        let renamedManifest = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .withoutEscapingSlashes])
        let renamed = try archive(manifest: renamedManifest, payload: ("payload.bin", package.payload))
        XCTAssertEqual(try ProtectedArchiveReader.extractKeyEnvelope(named: "payload.bin", from: renamed), package.payload)
        XCTAssertEqual(try ProtectedArchiveReader.archiveFormat(at: renamed), .fairPlay)
        // The payload reference names the only payload entry; a `0.payload` beside it is not read.
        assertInvalid(try archive(manifest: renamedManifest, payload: ("0.payload", package.payload)), "payload not where url names")
    }

    func testAmbiguousEnvelopeCannotFallBackToOlderFormat() throws {
        let plain = Data(#"{"uuid":"unused"}"#.utf8).base64EncodedString()
        let envelope = Data(#"{"arkavo:fpsProfile":"urn:arkavo:fairplay:key-envelope:1"}"#.utf8).base64EncodedString()
        let ambiguous = Data(#"{"uuid":"x","uuid":"y"}"#.utf8).base64EncodedString()
        let cases = [
            #"{"encryptionInformation":{"policy":"\#(plain)","policy":"\#(envelope)"}}"#,
            #"{"encryptionInformation":{"policy":"\#(plain)"},"encryptionInformation":{"policy":"\#(envelope)"}}"#,
            #"{"encryptionInformation":{"policy":"\#(ambiguous)"}}"#
        ]
        for json in cases {
            XCTAssertThrowsError(try ProtectedArchiveReader.validatedFairPlayArchive(Data(json.utf8)), json) { error in
                XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive, json)
            }
        }
    }

    func testRecordingWithSoundHasVideoThenAudio() throws {
        let archive = try XCTUnwrap(FairPlayArchive(manifest: F.manifest()))
        XCTAssertEqual(archive.policyUUID, uuid)
        XCTAssertEqual(archive.components, [.video, .audio])
        XCTAssertEqual(archive.keyIdentifiers, ["skd://\(uuid)/video", "skd://\(uuid)/audio"])
        XCTAssertEqual(archive.kasURL, F.kasURL)
        XCTAssertEqual(archive.wrappedKey, F.wrappedKey)
        XCTAssertEqual(FairPlayArchive(manifestData: try F.manifestData()), archive, "the bytes read as the dictionary does")
    }

    func testRecordingWithoutSoundHasVideoAlone() throws {
        let archive = try XCTUnwrap(FairPlayArchive(manifest: F.manifest(components: [F.video])))
        XCTAssertEqual(archive.components, [.video])
        XCTAssertEqual(archive.keyIdentifiers, ["skd://\(uuid)/video"])
    }

    func testTheArchiveNamesTheKeysTheDelegateAnswers() throws {
        for components in [[F.video, F.audio], [F.video]] {
            let data = try F.manifestData(components: components)
            let archive = try XCTUnwrap(FairPlayArchive(manifestData: data))
            let lite = FairPlayManifest(assetID: archive.policyUUID, kasURL: archive.kasURL, wrappedKey: archive.wrappedKey,
                                        algorithm: "AES-128-CBCS", iv: "", tdfManifestJSON: data)
            XCTAssertEqual(TDFContentKeyDelegate(manifest: lite).keyIdentifiers, archive.keyIdentifiers,
                           "\(archive.components)")
        }
        // Without the archive's manifest bytes the delegate answers one key, which no playlist of this profile asks for:
        // a player hands it the bytes.
        let archive = try XCTUnwrap(FairPlayArchive(manifestData: try F.manifestData()))
        let withoutBytes = FairPlayManifest(assetID: archive.policyUUID, kasURL: archive.kasURL, wrappedKey: archive.wrappedKey,
                                            algorithm: "AES-128-CBCS", iv: "")
        XCTAssertEqual(TDFContentKeyDelegate(manifest: withoutBytes).keyIdentifiers, ["skd://\(uuid)"])
    }

    func testProfileV1ManifestIsNotRead() {
        XCTAssertNil(FairPlayArchive(manifest: F.manifest(components: nil, keyAccessCount: 1)),
                     "one key for picture and sound, no arkavo:components")
    }

    func testComponentListMustHaveTheVersion2Shape() {
        let shortBinding = Data(repeating: 1, count: 16).base64EncodedString()
        let cases: [(String, Any)] = [
            ("empty", [[String: Any]]()),
            ("not a list", "video"),
            ("audio alone", [F.audio]),
            ("audio first", [F.audio, F.video]),
            ("video twice", [F.video, F.video]),
            ("a third component", [F.video, F.audio, F.audio]),
            ("kind is not the id", [["id": "video", "kind": "audio", "keyBinding": F.videoKeyBinding] as [String: Any]]),
            ("unknown kind", [F.video, ["id": "image", "kind": "image", "keyBinding": F.audioKeyBinding] as [String: Any]]),
            ("an extra key", [["id": "video", "kind": "video", "keyBinding": F.videoKeyBinding, "lang": "en"] as [String: Any]]),
            ("no keyBinding", [["id": "video", "kind": "video"] as [String: Any]]),
            ("keyBinding of 16 bytes", [["id": "video", "kind": "video", "keyBinding": shortBinding] as [String: Any]]),
            ("keyBinding not base64", [["id": "video", "kind": "video", "keyBinding": "%%%"] as [String: Any]]),
            ("keyBinding not a string", [["id": "video", "kind": "video", "keyBinding": 7] as [String: Any]]),
            ("an entry that is not an object", ["video"] as [Any]),
        ]
        for (label, components) in cases {
            let count = max((components as? [Any])?.count ?? 1, 1)
            XCTAssertNil(FairPlayArchive(manifest: F.manifest(components: components, keyAccessCount: count)), label)
        }
    }

    func testOneKeyAccessPerComponent() {
        XCTAssertNil(FairPlayArchive(manifest: F.manifest(keyAccessCount: 1)), "the audio without its key")
        XCTAssertNil(FairPlayArchive(manifest: F.manifest(keyAccessCount: 3)), "a key without a component")
        XCTAssertNil(FairPlayArchive(manifest: F.manifest(components: [F.video], keyAccessCount: 2)))
    }

    func testEveryKeyAccessNeedsAWrappedKeyAndAURL() {
        let good = F.keyAccessObject
        let bad: [[String: Any]] = [
            ["type": "wrapped", "url": F.kasURL],
            ["type": "wrapped", "wrappedKey": F.wrappedKey],
            ["type": "wrapped", "url": F.kasURL, "wrappedKey": ""],
            ["type": "wrapped", "url": 7, "wrappedKey": F.wrappedKey],
        ]
        for object in bad {
            XCTAssertNil(FairPlayArchive(manifest: F.manifest(keyAccess: [good, object])), "\(object)")
        }
        XCTAssertNil(FairPlayArchive(manifest: F.manifest(keyAccess: "not a list")))
        XCTAssertNil(FairPlayArchive(manifest: F.manifest(keyAccess: [good, "not an object"] as [Any])))
        XCTAssertNotNil(FairPlayArchive(manifest: F.manifest(keyAccess: [good, good])))
    }

    func testPolicyUUIDIsReadInEitherCaseAndLowercased() throws {
        let bad: [Any] = ["", "3f1c9e2a7b4d4e8f9a215c6d7e8f9a0b", "{\(uuid)}", "urn:uuid:\(uuid)", "\(uuid)/x", 7]
        for value in bad {
            XCTAssertNil(FairPlayArchive(manifest: F.manifest(uuid: value)), "\(value)")
        }
        // The reader's side: an archive another writer made with an uppercase uuid plays, under the lowercase
        // Policy ID the delegate and the catalog reader use.
        let data = try JSONSerialization.data(withJSONObject: F.manifest(uuid: uuid.uppercased()))
        let archive = try XCTUnwrap(FairPlayArchive(manifestData: data))
        XCTAssertEqual(archive.policyUUID, uuid)
        XCTAssertEqual(archive.keyIdentifiers, ["skd://\(uuid)/video", "skd://\(uuid)/audio"])
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: data), uuid)
        let lite = FairPlayManifest(assetID: archive.policyUUID, kasURL: archive.kasURL, wrappedKey: archive.wrappedKey,
                                    algorithm: "AES-128-CBCS", iv: "", tdfManifestJSON: data)
        XCTAssertEqual(TDFContentKeyDelegate(manifest: lite).keyIdentifiers, archive.keyIdentifiers)
    }

    func testPolicyWithADuplicateKeyIsNotRead() {
        // Two parsers can read a repeated key differently, so FairPlayPolicy.policyID(ofPolicyBase64:) refuses the
        // policy, and so does this reader.
        let components = #"[{"id":"video","kind":"video","keyBinding":"\#(F.videoKeyBinding)"}]"#
        /// A video-only manifest, one key access, with `policy` stored verbatim.
        func manifest(_ policy: String) -> [String: Any] {
            var info = F.manifest(rawPolicy: Data(policy.utf8).base64EncodedString())["encryptionInformation"] as! [String: Any]
            info["keyAccess"] = [F.keyAccessObject]
            return ["encryptionInformation": info]
        }
        XCTAssertNotNil(FairPlayArchive(manifest: manifest(#"{"arkavo:components":\#(components),"uuid":"\#(uuid)"}"#)))
        XCTAssertNil(FairPlayArchive(manifest: manifest(#"{"arkavo:components":\#(components),"uuid":"\#(uuid)","uuid":"\#(uuid)"}"#)),
                     "the uuid twice")
    }

    func testAPolicyThatSpellsUUIDInAnotherCaseIsNoFairPlayArchive() throws {
        // Strict policy JSON parsing: at the top level of the policy no member other than `uuid` equals `uuid`
        // ignoring ASCII case.
        func manifestData(adding name: String?) throws -> Data {
            let root = F.manifest()
            let info = try XCTUnwrap(root["encryptionInformation"] as? [String: Any])
            let encoded = try XCTUnwrap(info["policy"] as? String)
            var policy = try XCTUnwrap(
                JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: encoded))) as? [String: Any])
            if let name { policy[name] = "0f0e0d0c-0b0a-4908-8706-050403020100" }
            let rewritten = try JSONSerialization.data(withJSONObject: policy, options: [.sortedKeys])
            return try JSONSerialization.data(withJSONObject: F.manifest(rawPolicy: rewritten.base64EncodedString()))
        }
        XCTAssertNotNil(FairPlayArchive(manifestData: try manifestData(adding: nil)), "the policy as it is")
        XCTAssertNotNil(FairPlayArchive(manifestData: try manifestData(adding: "uuids")), "another name")
        for name in ["UUID", "Uuid"] {
            let data = try manifestData(adding: name)
            XCTAssertNil(FairPlayArchive(manifestData: data), name)
            XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: data), "\(name): and it gives no Policy ID")
            // It declares the FairPlay profile and fails it, so it reads as malformed, never as another format.
            XCTAssertThrowsError(try ProtectedArchiveReader.validatedFairPlayArchive(data), name) { error in
                XCTAssertEqual(error as? RecordingProtectionError, .invalidTDFArchive, name)
            }
            // The delegate reads the same policy the same way: it has no keys, so no key request is ever made.
            let lite = FairPlayManifest(assetID: uuid, kasURL: F.kasURL, wrappedKey: F.wrappedKey,
                                        algorithm: "AES-128-CBCS", iv: "", tdfManifestJSON: data)
            XCTAssertEqual(TDFContentKeyDelegate(manifest: lite).keyIdentifiers, [], name)
        }
    }

    func testUndecodablePolicyIsNotRead() {
        let bad: [Any] = ["%%%not-base64%%%", Data("not json".utf8).base64EncodedString(),
                          Data("[1,2]".utf8).base64EncodedString(), 42]
        for value in bad {
            XCTAssertNil(FairPlayArchive(manifest: F.manifest(rawPolicy: value)), "\(value)")
        }
        XCTAssertNil(FairPlayArchive(manifest: [:]))
        XCTAssertNil(FairPlayArchive(manifestData: Data("not json".utf8)))
    }

    func testExtractManifestDataReturnsStoredBytes() throws {
        let raw = Data(#"{"encryptionInformation":{"policy":"eyJ9"},  "z":1}"#.utf8) // odd spacing must survive
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).tdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let archive = try Archive(url: url, accessMode: .create)
        try archive.addEntry(with: "manifest.json", type: .file, uncompressedSize: Int64(raw.count),
                             provider: { position, size in raw.subdata(in: Int(position) ..< Int(position) + size) })

        XCTAssertEqual(try ProtectedArchiveReader.extractManifestData(from: url), raw)
        XCTAssertEqual(try ProtectedArchiveReader.extractManifest(from: url)["z"] as? Int, 1)
    }
}

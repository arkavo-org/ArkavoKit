import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// What an entry's metadata takes from its recording's `manifest.json`: the policy body's exact bytes, the one
/// KAS URL and the attribute FQNs, and nothing else of the policy. Offline.
final class CatalogMetadataBuilderTests: XCTestCase {
    /// A manifest whose policy is exactly `policyJSON`, with one key access object per URL.
    private func manifest(policyJSON: String, kasURLs: [String] = [CatalogFixtures.kasURL]) throws -> Data {
        let root: [String: Any] = [
            "encryptionInformation": [
                "keyAccess": kasURLs.map { ["url": $0, "wrappedKey": "AAAA"] },
                "policy": Data(policyJSON.utf8).base64EncodedString(),
            ],
            "payload": ["mimeType": "application/json"],
        ]
        return try JSONSerialization.data(withJSONObject: root)
    }

    func testARecordingsBodyIsCopiedByteForByte() throws {
        let policy = try RecordingPolicy(manifestJSON: CatalogFixtures.recordingManifest, scheme: .shipped)
        XCTAssertEqual(policy.body, CatalogFixtures.recordingBody)
        XCTAssertEqual(policy.kasURL, CatalogFixtures.kasURL)
        XCTAssertEqual(policy.attributeFQNs.first, CatalogFixtures.campaignFQN)
        XCTAssertEqual(policy.attributeFQNs.count, 5)
        // The seal accepts it as one JSON object.
        XCTAssertNoThrow(try CatalogTDFSealer.policy(body: policy.body, uuid: UUID()))
    }

    func testValuesKeepTheirTextAndEscapes() throws {
        // Numbers keep their text (1.0 is not 1), escaped quotes and braces stay inside their strings, and
        // whitespace inside a value is kept.
        let body = #"{"dataAttributes": [ {"attribute":"https://patreon.arkavo.com/attr/campaign/value/1","x":1.0} ],"dissem":["a\"}]{b","c\/d"]}"#
        let policy = try RecordingPolicy(manifestJSON: manifest(policyJSON: #"{"uuid":"u","body":\#(body)}"#), scheme: .shipped)
        XCTAssertEqual(String(decoding: policy.body, as: UTF8.self), body)
        XCTAssertEqual(policy.attributeFQNs, ["https://patreon.arkavo.com/attr/campaign/value/1"])
    }

    func testOnlyTheAttributesAndTheDisseminationListCarryOver() throws {
        // A body that also holds other members: only `dataAttributes` and `dissem` are kept, each as its exact bytes.
        let body = #"{"arkavo:classification":{"filter":"passed"},"dataAttributes":[{"attribute":"https://a.example/x"}],"dissem":[]}"#
        let policy = try RecordingPolicy(manifestJSON: manifest(
            policyJSON: #"{"uuid":"u","arkavo:components":[],"body":\#(body)}"#), scheme: .shipped)
        XCTAssertEqual(String(decoding: policy.body, as: UTF8.self),
                       #"{"dataAttributes":[{"attribute":"https://a.example/x"}],"dissem":[]}"#)
    }

    func testOnlyAttributeFQNsTheFormatAcceptsAreListedAndAtMost32() throws {
        let attributes = (0..<40).map { #"{"attribute":"https://a.example/\#($0)"}"# } + [#"{"attribute":"http://plain.example"}"#]
        let body = #"{"dataAttributes":[\#(attributes.joined(separator: ","))]}"#
        let policy = try RecordingPolicy(manifestJSON: manifest(policyJSON: #"{"uuid":"u","body":\#(body)}"#), scheme: .shipped)
        XCTAssertEqual(policy.attributeFQNs.count, 32)
        XCTAssertEqual(policy.attributeFQNs.first, "https://a.example/0")
        XCTAssertFalse(policy.attributeFQNs.contains("http://plain.example"))
    }

    /// A value that says what a recording shows stays among the attributes the metadata lists.
    func testAMarkingAttributeStaysAmongTheListedAttributes() throws {
        let mark = "https://example.com/attr/shows/value/violence"
        let attributes = ["https://patreon.arkavo.com/attr/campaign/value/1234567", mark]
        let dataAttributes = attributes.map { #"{"attribute":"\#($0)"}"# }.joined(separator: ",")
        let body = #"{"dataAttributes":[\#(dataAttributes)],"dissem":[]}"#
        let scheme = ContentMarkingScheme(attributePrefixes: ["https://example.com/attr/shows/value/"]) { _ in ContentMarking() }
        let policy = try RecordingPolicy(manifestJSON: manifest(policyJSON: #"{"uuid":"u","body":\#(body)}"#), scheme: scheme)

        XCTAssertEqual(policy.attributeFQNs, attributes)
    }

    func testAManifestThatCantGiveAPolicyIsRefused() throws {
        let body = #"{"uuid":"u","body":{"dataAttributes":[],"dissem":[]}}"#
        let cases: [(String, Data, CatalogRecordingPolicyError)] = [
            ("not JSON", Data("nope".utf8), .unreadableManifest),
            ("no policy", try JSONSerialization.data(withJSONObject: ["encryptionInformation": ["keyAccess": []]]),
             .unreadableManifest),
            ("no KAS", try manifest(policyJSON: body, kasURLs: []), .notOneKAS),
            ("two KAS URLs", try manifest(policyJSON: body, kasURLs: [CatalogFixtures.kasURL, "https://platform.arkavo.net/"]),
             .notOneKAS),
            ("no body", try manifest(policyJSON: #"{"uuid":"u"}"#), .noPolicyBody),
            ("a body that is not an object", try manifest(policyJSON: #"{"uuid":"u","body":[]}"#), .noPolicyBody),
            ("a repeated member", try manifest(policyJSON: #"{"uuid":"u","body":{},"body":{}}"#), .noPolicyBody),
        ]
        for (reason, manifest, expected) in cases {
            XCTAssertThrowsError(try RecordingPolicy(manifestJSON: manifest, scheme: .shipped), reason) {
                XCTAssertEqual($0 as? CatalogRecordingPolicyError, expected, reason)
            }
        }
        // The same URL twice is one KAS.
        XCTAssertNoThrow(try RecordingPolicy(manifestJSON: manifest(
            policyJSON: body, kasURLs: [CatalogFixtures.kasURL, CatalogFixtures.kasURL]), scheme: .shipped))
    }

    func testRawMembersAreExactSpansOfOneObject() {
        let json = Data(#"  { "a" : "x\"y" , "b":{"c":[1,2,{"d":"}"}]}, "eA":true }  "#.utf8)
        let members = RawJSON.members(of: json)
        XCTAssertEqual(members?["a"].map { String(decoding: $0, as: UTF8.self) }, #""x\"y""#)
        XCTAssertEqual(members?["b"].map { String(decoding: $0, as: UTF8.self) }, #"{"c":[1,2,{"d":"}"}]}"#)
        XCTAssertEqual(members?["eA"].map { String(decoding: $0, as: UTF8.self) }, "true", "names are decoded")
        XCTAssertNil(RawJSON.members(of: Data("[]".utf8)))
        XCTAssertNil(RawJSON.members(of: Data(#"{"a":1} {}"#.utf8)), "nothing after the object")
        XCTAssertNil(RawJSON.members(of: Data(#"{"a":1,"a":2}"#.utf8)), "no repeated name")
        XCTAssertNil(RawJSON.members(of: Data(#"{"a":[1,}"#.utf8)), "not JSON")
        XCTAssertEqual(RawJSON.members(of: Data("{}".utf8)), [:])
    }

    func testTheNestedMetadataIsOneTo65536Bytes() async throws {
        let policy = try RecordingPolicy(manifestJSON: CatalogFixtures.recordingManifest, scheme: .shipped)
        let publication = CatalogFixtures.publication("rec-a")
        for size in [1, ArkavoCatalog.CreatorCatalog.maxMetadataSize] {
            let sealed = try await CatalogMetadataBuilder.seal(
                publication, version: 1, policy: policy, sealer: FixedSizeSealer(size: size))
            XCTAssertEqual(sealed.count, size)
        }
        for size in [0, ArkavoCatalog.CreatorCatalog.maxMetadataSize + 1] {
            do {
                _ = try await CatalogMetadataBuilder.seal(
                    publication, version: 1, policy: policy, sealer: FixedSizeSealer(size: size))
                XCTFail("\(size) bytes were nested")
            } catch {
                XCTAssertEqual(error as? CatalogRecordingPolicyError, .metadataTooLarge, "\(size) bytes")
            }
        }
    }
}

/// A sealer whose every seal is `size` bytes: what the metadata's size bound reads.
private struct FixedSizeSealer: CatalogTDFSealing {
    let size: Int

    func seal(_: Data, policy _: CatalogTDFPolicy, mimeType _: String) async throws -> Data {
        Data(repeating: 0x5A, count: size)
    }

    func open(_: Data, token _: String) async throws -> Data { Data() }

    func openAll(_ ztdfs: [Data], token _: String) async throws -> [Data?] { ztdfs.map { _ in nil } }
}

/// The recordings' manifests a device keeps for the check, in a temporary directory.
final class CatalogManifestDirectoryTests: XCTestCase {
    func testKeepsOneManifestPerPayloadHashAcrossInstances() throws {
        let store = CatalogFixtures.manifestStore(for: self)
        XCTAssertNil(store.manifest(payloadHash: CatalogFixtures.hashA))
        try store.store(Data("first".utf8), for: CatalogFixtures.hashA)
        try store.store(Data("second".utf8), for: CatalogFixtures.hashA)
        try store.store(Data("other".utf8), for: CatalogFixtures.hashB)

        // Another instance over the same folder, as after a relaunch.
        let reopened = CatalogManifestDirectory(directory: store.directory)
        XCTAssertEqual(reopened.manifest(payloadHash: CatalogFixtures.hashA), Data("second".utf8))
        XCTAssertEqual(reopened.manifest(payloadHash: CatalogFixtures.hashB), Data("other".utf8))
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.path).sorted()
        XCTAssertEqual(files, ["\(CatalogFixtures.hashA).json", "\(CatalogFixtures.hashB).json"])
    }

    func testOnlyAPayloadHashNamesAFile() throws {
        let store = CatalogFixtures.manifestStore(for: self)
        for name in ["../escape", "", String(repeating: "A", count: 64), String(repeating: "a", count: 63)] {
            XCTAssertThrowsError(try store.store(Data("x".utf8), for: name), name)
            XCTAssertNil(store.manifest(payloadHash: name), name)
        }
    }

    /// The size of the payload plays no part in what the folder answers, and a source with nothing answers nil.
    func testAnswersThroughTheStoreProtocol() async throws {
        let store: any CatalogManifestStore = CatalogFixtures.manifestStore(for: self)
        let requests = [CatalogFixtures.hashA, CatalogFixtures.hashB].map {
            CatalogManifestRequest(contentID: "rec", payloadHash: $0, payloadSize: 7)
        }
        let manifest = RecordingManifest(json: Data("kept".utf8), proof: .hashedArchive)
        let itsOwn = RecordingManifest(json: manifest.json, proof: .kept)
        try await store.store(manifest, for: CatalogFixtures.hashA)
        let kept = await store.keptManifest(for: CatalogFixtures.hashA, size: 7)
        XCTAssertEqual(kept, itsOwn)
        let missing = try await store.manifest(for: CatalogFixtures.hashB, size: 7)
        XCTAssertNil(missing)
        let found = try await store.manifests(for: requests)
        XCTAssertEqual(found, [CatalogFixtures.hashA: itsOwn])
        let title = await store.title(of: requests[0], policyID: nil)
        XCTAssertNil(title)
    }

    /// A source that can't be reached ends the update; one that fails otherwise has no manifest.
    func testASourcesErrorsAreNoManifestUnlessItCouldNotBeReached() async throws {
        struct Unreadable: Error {}
        let requests = [CatalogFixtures.hashA, CatalogFixtures.hashB].map {
            CatalogManifestRequest(contentID: "rec", payloadHash: $0, payloadSize: 7)
        }
        let manifest = RecordingManifest(json: Data("b".utf8), proof: .verifiedRanges)
        let broken = SourceOfManifests { hash in
            if hash == CatalogFixtures.hashA { throw Unreadable() }
            return manifest
        }
        let found = try await broken.manifests(for: requests)
        XCTAssertEqual(found, [CatalogFixtures.hashB: manifest])
        for error in [URLError(.notConnectedToInternet), CancellationError()] as [any Error] {
            do {
                _ = try await SourceOfManifests { _ in throw error }.manifests(for: requests)
                XCTFail("\(error) was swallowed")
            } catch {}
        }
    }
}

/// A source that isn't a folder: whatever `answer` gives for a payload hash.
private struct SourceOfManifests: CatalogManifestStore {
    let answer: @Sendable (String) throws -> RecordingManifest?

    func manifest(for payloadHash: String, size _: UInt64) async throws -> RecordingManifest? { try answer(payloadHash) }
    func keptManifest(for _: String, size _: UInt64) async -> RecordingManifest? { nil }
    func store(_: RecordingManifest, for _: String) async throws {}
}

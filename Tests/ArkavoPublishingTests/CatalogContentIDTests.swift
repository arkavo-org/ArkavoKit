import ArkavoCatalog
@testable import ArkavoPublishing
import CryptoKit
import XCTest

/// The catalog contentID of a recording is its Policy ID; how a recording is matched to its entry; which entries a
/// publish may replace.
final class CatalogContentIDTests: XCTestCase {
    /// The policy uuid both recording fixtures carry.
    static let fixturePolicyUUID = "1c2d3e4f-0000-4000-8000-00000000000a"

    private func policyJSON(uuid: Any?) -> Data {
        var policy: [String: Any] = ["body": ["dataAttributes": [[String: String]](), "dissem": [String]()]]
        if let uuid { policy["uuid"] = uuid }
        return try! JSONSerialization.data(withJSONObject: policy, options: [.sortedKeys])
    }

    private func manifest(policy: Data?) -> Data {
        var information: [String: Any] = ["keyAccess": [[String: String]]()]
        if let policy { information["policy"] = policy.base64EncodedString() }
        return try! JSONSerialization.data(withJSONObject: ["encryptionInformation": information], options: [.sortedKeys])
    }

    // MARK: - Shape

    func testUUIDShapeIsJudgedByHyphensAndHexDigitsNeverByLength() {
        let lower = Self.fixturePolicyUUID
        let upper = lower.uppercased()
        XCTAssertTrue(CatalogContentID.isUUIDShaped(lower))
        XCTAssertTrue(CatalogContentID.isUUIDShaped(upper), "either case is UUID-shaped")
        XCTAssertTrue(CatalogContentID.isUUIDShaped("1C2d3E4f-0000-4000-8000-00000000000a"))
        XCTAssertTrue(CatalogContentID.isPolicyID(lower))
        XCTAssertFalse(CatalogContentID.isPolicyID(upper), "a Policy ID is lowercase")
        XCTAssertFalse(CatalogContentID.isPolicyID("1C2d3E4f-0000-4000-8000-00000000000a"))

        let fileKey = CatalogContentID.fileKey(forRecordingFileName: "Recording 1.mov")
        XCTAssertEqual(fileKey.utf8.count, 36, "as long as a UUID")
        let notShaped = [
            fileKey,
            "rec-0123456789abcdef0123456789abcdef",
            "",
            "1c2d3e4f-0a0b-4c0d-8e0f-01234567898",        // 35 bytes
            "1c2d3e4f-0000-4000-8000-00000000000a0",      // 37 bytes
            "1c2d3e4fb-884-4c0d-8e0f-2123456789ab",       // a hyphen one place late
            "1c2d3e4f-0a0b-4c0d-8e0f2-123456789ab",
            "1c2d3e4f_0a0b_4c0d_8e0f_2123456789ab",
            "1c2d3e4f-0a0b-4c0d-8e0f-01234567898g",       // not a hex digit
            "1c2d3e4f-0a0b-4c0d-8e0f-01234567898-",
            "{1c2d3e4f-0a0b-4c0d-8e0f-0123456789}",
            "1c2d3e4f-0a0b-4c0d-8e0f-0123456789８",        // a full-width digit: 36 characters, 38 bytes
            " 1c2d3e4f-0a0b-4c0d-8e0f-01234567898",
        ]
        for id in notShaped {
            XCTAssertFalse(CatalogContentID.isUUIDShaped(id), id)
            XCTAssertFalse(CatalogContentID.isPolicyID(id), id)
        }
    }

    // MARK: - The reader

    func testTheReaderGivesTheManifestsPolicyUUID() {
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: CatalogFixtures.recordingManifest), Self.fixturePolicyUUID)
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: CatalogFixtures.rsaRecordingManifest),
                       Self.fixturePolicyUUID, "the key wrap doesn't change the Policy ID")
        let minimal = CatalogFixtures.recordingManifest(
            attributes: [CatalogFixtures.campaignFQN], policyID: "0f0e0d0c-0b0a-4908-8706-050403020100")
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: minimal), "0f0e0d0c-0b0a-4908-8706-050403020100")
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: policyJSON(uuid: Self.fixturePolicyUUID))),
                       Self.fixturePolicyUUID)
    }

    func testTheReaderRefusesWhatIsNotAPolicyID() {
        func read(_ uuid: Any?) -> String? {
            CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: policyJSON(uuid: uuid)))
        }
        XCTAssertNil(read(nil), "no uuid")
        XCTAssertNil(read(""), "an empty uuid")
        XCTAssertNil(read(7), "not a string")
        XCTAssertNil(read("rec-0123456789abcdef0123456789abcdef"), "36 bytes, but no UUID")
        XCTAssertNil(read("1c2d3e4f0a0b4c0d8e0f2123456789ab"), "no hyphens")
        XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: nil)), "no policy")
        XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: Data("[]".utf8))), "the policy is no object")
        XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: Data()), "no manifest")
        XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: Data("not json".utf8)))

        // A manifest two parsers could read differently names no item.
        let policy = policyJSON(uuid: Self.fixturePolicyUUID).base64EncodedString()
        let other = policyJSON(uuid: "0f0e0d0c-0b0a-4908-8706-050403020100").base64EncodedString()
        let repeated = Data(#"{"encryptionInformation":{"policy":"\#(policy)"},"encryptionInformation":{"policy":"\#(other)"}}"#.utf8)
        XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: repeated), "a repeated key")
        let repeatedUUID = Data(#"{"uuid":"\#(Self.fixturePolicyUUID)","uuid":"0f0e0d0c-0b0a-4908-8706-050403020100","body":{}}"#.utf8)
        XCTAssertNil(CatalogContentID.policyUUID(ofPolicyJSON: repeatedUUID), "a policy that repeats its uuid")
        XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: repeatedUUID)),
                     "and the manifest that carries such a policy")
    }

    func testStrictPolicyJSONParsingRefusesAPolicyThatSpellsUUIDInAnotherCase() {
        let first = Self.fixturePolicyUUID
        let second = "0f0e0d0c-0b0a-4908-8706-050403020100"
        func policy(_ members: String, body: String = #"{"dataAttributes":[],"dissem":[]}"#) -> Data {
            Data(#"{\#(members),"body":\#(body)}"#.utf8)
        }
        let refused: [(String, Data)] = [
            ("uuid, then UUID", policy(#""uuid":"\#(first)","UUID":"\#(second)""#)),
            ("UUID, then uuid", policy(#""UUID":"\#(second)","uuid":"\#(first)""#)),
            ("uuid, then Uuid", policy(#""uuid":"\#(first)","Uuid":"\#(second)""#)),
            ("Uuid, then uuid", policy(#""Uuid":"\#(second)","uuid":"\#(first)""#)),
            ("both spellings with one value", policy(#""uuid":"\#(first)","UUID":"\#(first)""#)),
            ("UUID alone", policy(#""UUID":"\#(first)""#)),
            ("Uuid alone", policy(#""Uuid":"\#(first)""#)),
        ]
        for (reason, json) in refused {
            XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: json)), reason)
            XCTAssertNil(CatalogContentID.policyUUID(ofPolicyJSON: json), reason)
            XCTAssertThrowsError(try CatalogContentID.assetID(forPolicyJSON: json), reason) { error in
                XCTAssertEqual(error as? FairPlayProtectionError, .invalidPolicyID, reason)
            }
        }

        // A policy that spells it once, as `uuid`, reads as it always has.
        let normal = policy(#""uuid":"\#(first)""#)
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: normal)), first)
        XCTAssertEqual(CatalogContentID.policyUUID(ofPolicyJSON: normal), first)
        XCTAssertEqual(try CatalogContentID.assetID(forPolicyJSON: normal), first)
        // The rule is about the policy's own members: a member below it, and a member with another name, change nothing.
        let nested = policy(#""uuid":"\#(first)""#, body: #"{"UUID":"\#(second)","dataAttributes":[],"dissem":[]}"#)
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: nested)), first)
        let otherName = policy(#""uuid":"\#(first)","UUIDs":"\#(second)""#)
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: otherName)), first)
        // The comparison ignores ASCII case only: a name with a letter outside ASCII is another name.
        let notASCII = policy(#""uuid":"\#(first)","UUİD":"\#(second)""#)
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: notASCII)), first)
        XCTAssertTrue(CatalogContentID.hasOneSpellingOfUUID(["uuid": first, "ｕｕｉｄ": second]), "full-width letters")
        XCTAssertFalse(CatalogContentID.hasOneSpellingOfUUID(["uuid": first, "uUiD": second]))
    }

    func testAReaderLowercasesTheManifestsUUIDAndAWriterNeverDoes() {
        let lower = Self.fixturePolicyUUID
        let upper = lower.uppercased()
        let mixed = "1C2d3E4f-0000-4000-8000-00000000000a"
        // The reader: the hyphenated form in either case, lowercased at once.
        for uuid in [lower, upper, mixed] {
            XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: policyJSON(uuid: uuid))), lower, uuid)
        }
        let uppercaseFixture = CatalogFixtures.recordingManifest(attributes: [CatalogFixtures.campaignFQN], policyID: upper)
        XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: uppercaseFixture), lower)
        // The writer's side stays strict: what is protected or listed under is lowercase already, or refused.
        XCTAssertEqual(CatalogContentID.policyUUID(ofPolicyJSON: policyJSON(uuid: lower)), lower)
        XCTAssertNil(CatalogContentID.policyUUID(ofPolicyJSON: policyJSON(uuid: upper)), "never lowercased for a writer")
        XCTAssertNil(CatalogContentID.policyUUID(ofPolicyJSON: policyJSON(uuid: mixed)))
        XCTAssertThrowsError(try CatalogContentID.assetID(forPolicyJSON: policyJSON(uuid: upper)))

        // An entry's UUID-shaped contentID names a Policy ID in either case.
        XCTAssertTrue(CatalogContentID.names(lower, policyID: lower))
        XCTAssertTrue(CatalogContentID.names(upper, policyID: lower))
        XCTAssertTrue(CatalogContentID.names(mixed, policyID: lower))
        XCTAssertFalse(CatalogContentID.names("0f0e0d0c-0b0a-4908-8706-050403020100", policyID: lower))
    }

    /// This module's reader and ArkavoCatalog's publication check each read a manifest's Policy ID. They must agree, or a
    /// recording listed under one id would be checked under another.
    func testThisModuleAndArkavoCatalogReadTheSamePolicyIDFromAManifest() throws {
        let lower = Self.fixturePolicyUUID
        for uuid in [lower, lower.uppercased(), "1C2d3E4f-0000-4000-8000-00000000000a"] {
            let json = manifest(policy: policyJSON(uuid: uuid))
            XCTAssertEqual(CatalogContentID.policyUUID(ofManifestJSON: json), lower, uuid)
            XCTAssertEqual(try XCTUnwrap(CatalogTDFManifest(manifestJSON: json)).policyID, lower, uuid)
        }
        // What is not UUID-shaped is no Policy ID to either reader.
        for uuid in ["rec-1c2d3e4f0a0b4c0d8e0f2123456789ab", "1c2d3e4f0a0b4c0d8e0f2123456789ab", ""] {
            let json = manifest(policy: policyJSON(uuid: uuid))
            XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: json), uuid)
            XCTAssertNil(try XCTUnwrap(CatalogTDFManifest(manifestJSON: json)).policyID, uuid)
            XCTAssertEqual(CatalogField.isUUIDShaped(uuid), CatalogContentID.isUUIDShaped(uuid), uuid)
        }
        XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: policyJSON(uuid: nil))))
        XCTAssertNil(try XCTUnwrap(CatalogTDFManifest(manifestJSON: manifest(policy: policyJSON(uuid: nil)))).policyID)
        for shaped in [lower, lower.uppercased()] {
            XCTAssertTrue(CatalogField.isUUIDShaped(shaped), shaped)
            XCTAssertTrue(CatalogContentID.isUUIDShaped(shaped), shaped)
        }
        // A policy that spells `uuid` another way has no Policy ID here, and no readable manifest for ArkavoCatalog.
        let twoSpellings = try JSONSerialization.data(
            withJSONObject: ["uuid": lower, "UUID": "0f0e0d0c-0b0a-4908-8706-050403020100", "body": [String: String]()])
        XCTAssertNil(CatalogContentID.policyUUID(ofManifestJSON: manifest(policy: twoSpellings)))
        XCTAssertNil(CatalogTDFManifest(manifestJSON: manifest(policy: twoSpellings)))
    }

    func testALinkBeforeAReprotectNeedsTheArchiveProvenToBeTheListedPayload() {
        let uuid = Self.fixturePolicyUUID
        let listed = CatalogFixtures.hashA
        func link(policyUUID: String? = uuid, listedPayloadHash: String? = listed, archiveHash: String? = listed) -> String? {
            CatalogContentID.linkBeforeReprotect(
                policyUUID: policyUUID, listedPayloadHash: listedPayloadHash, archiveHash: archiveHash)
        }
        XCTAssertEqual(link(), uuid, "listed under its Policy ID, and the archive is that entry's payload")
        XCTAssertNil(link(archiveHash: CatalogFixtures.hashB),
                     "another payload under the same Policy ID: no link, so no later Update drops that entry")
        XCTAssertNil(link(archiveHash: nil), "an archive that couldn't be hashed proves nothing")
        XCTAssertNil(link(listedPayloadHash: nil), "the catalog doesn't list the Policy ID")
        XCTAssertNil(link(policyUUID: nil), "no FairPlay archive, no Policy ID")
        XCTAssertNil(link(archiveHash: listed.uppercased()), "hashes are compared as they are written")
    }

    func testTheAssetIDIsThePolicyUUID() async throws {
        let uuid = try XCTUnwrap(UUID(uuidString: "0F0E0D0C-0B0A-4908-8706-050403020100"))
        let clean = try await SafetyFilter.classify(
            videoAt: GoldenMovies.plain, declaration: ContentDeclaration(nudity: false, violence: false),
            analyzer: StubSensitiveContentAnalyzer(findings: .success(SensitiveContentFindings(isSensitive: false, detected: []))))
        let minted = try TDFPolicyBuilder.policyJSON(
            attributeFQNs: [CatalogFixtures.campaignFQN], classification: clean, uuid: uuid)
        XCTAssertEqual(try CatalogContentID.assetID(forPolicyJSON: minted), "0f0e0d0c-0b0a-4908-8706-050403020100",
                       "the policy built here is lowercase, whatever the UUID's own text")
        XCTAssertEqual(CatalogContentID.policyUUID(ofPolicyJSON: minted), "0f0e0d0c-0b0a-4908-8706-050403020100")

        for refused in [policyJSON(uuid: Self.fixturePolicyUUID.uppercased()), policyJSON(uuid: nil),
                        policyJSON(uuid: "recording"), Data("{}".utf8), Data()] {
            XCTAssertThrowsError(try CatalogContentID.assetID(forPolicyJSON: refused)) { error in
                XCTAssertEqual(error as? FairPlayProtectionError, .invalidPolicyID)
            }
        }
    }

    // MARK: - The file-name id

    func testTheFileKeyIsAStableHashOfTheRecordingFileName() {
        let id = CatalogContentID.fileKey(forRecordingFileName: "Recording 2026-10-16 at 09.12.44.mov")
        XCTAssertEqual(id, CatalogContentID.fileKey(forRecordingFileName: "Recording 2026-10-16 at 09.12.44.mov"))
        XCTAssertTrue(id.hasPrefix("rec-"))
        XCTAssertEqual(id.count, 36)
        XCTAssertNotEqual(id, CatalogContentID.fileKey(forRecordingFileName: "Recording 2026-10-16 at 09.12.45.mov"))
        // `rec-` and the first 32 hex characters of SHA-256 of the name.
        let hex = SHA256.hash(data: Data("a.mov".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(CatalogContentID.fileKey(forRecordingFileName: "a.mov"), "rec-" + hex.prefix(32))
    }

    // MARK: - The match

    func testCatalogIDResolvesByPolicyIDThenLinkThenFileKey() {
        let uuid = Self.fixturePolicyUUID
        let earlier = "0f0e0d0c-0b0a-4908-8706-050403020100"
        let name = "Recording 1.mov"
        let key = CatalogContentID.fileKey(forRecordingFileName: name)

        func resolve(policyUUID: String? = uuid, listed: Set<String>, linked: Set<String> = [])
            -> (publishID: String?, listedID: String?) {
            CatalogContentID.catalogID(policyUUID: policyUUID, fileName: name, isListed: listed.contains,
                                       recordedForFile: linked)
        }

        // Not listed at all.
        var ids = resolve(listed: [])
        XCTAssertEqual(ids.publishID, uuid)
        XCTAssertNil(ids.listedID)
        // Listed under its Policy ID, which wins over everything else.
        ids = resolve(listed: [uuid, earlier, key], linked: [earlier])
        XCTAssertEqual(ids.listedID, uuid)
        // Listed under a contentID this device linked to the file: the earlier archive's.
        ids = resolve(listed: [earlier, key], linked: [earlier])
        XCTAssertEqual(ids.publishID, uuid)
        XCTAssertEqual(ids.listedID, earlier, "a link before the file-name id")
        // A link whose entry is gone doesn't count.
        ids = resolve(listed: [key], linked: [earlier])
        XCTAssertEqual(ids.listedID, key)
        // Two links listed: the first in byte order, so every render agrees.
        ids = resolve(listed: ["rec-renamed", earlier], linked: ["rec-renamed", earlier])
        XCTAssertEqual(ids.listedID, earlier)
        // Listed under the file-name id only.
        ids = resolve(listed: [key])
        XCTAssertEqual(ids.listedID, key)
        // An entry of another recording is no match.
        ids = resolve(listed: [earlier, "rec-other"])
        XCTAssertNil(ids.listedID)
        // No FairPlay archive: nothing to publish, but the file-name id and the links still match.
        ids = resolve(policyUUID: nil, listed: [key])
        XCTAssertNil(ids.publishID)
        XCTAssertEqual(ids.listedID, key)
        ids = resolve(policyUUID: nil, listed: [earlier], linked: [earlier])
        XCTAssertEqual(ids.listedID, earlier)
    }

    func testLinksAreReadByTheRecordingsFile() {
        let key = CatalogContentID.fileKey(forRecordingFileName: "Recording 1.mov")
        let other = CatalogContentID.fileKey(forRecordingFileName: "Recording 2.mov")
        let links = ["id-a": key, "id-b": other, "id-c": key]
        XCTAssertEqual(CatalogContentID.recorded(forFileName: "Recording 1.mov", in: links), ["id-a", "id-c"])
        XCTAssertEqual(CatalogContentID.recorded(forFileName: "Recording 2.mov", in: links), ["id-b"])
        XCTAssertEqual(CatalogContentID.recorded(forFileName: "Recording 3.mov", in: links), [])
        XCTAssertEqual(CatalogContentID.recorded(forFileName: "Recording 1.mov", in: [:]), [])
    }

    // MARK: - Replacing

    func testReplacementCandidatesAreTheFileKeyAndTheLinksNeverThePublicationItself() {
        let uuid = Self.fixturePolicyUUID
        let earlier = "0f0e0d0c-0b0a-4908-8706-050403020100"
        let name = "Recording 1.mov"
        let key = CatalogContentID.fileKey(forRecordingFileName: name)

        XCTAssertEqual(CatalogContentID.replacementCandidates(publishing: uuid, fileName: name, recordedForFile: []), [key])
        XCTAssertEqual(
            CatalogContentID.replacementCandidates(publishing: uuid, fileName: name, recordedForFile: [earlier, "rec-renamed"]),
            [key, earlier, "rec-renamed"], "the file-name id, then the links in byte order")
        XCTAssertEqual(
            CatalogContentID.replacementCandidates(publishing: uuid, fileName: name, recordedForFile: [uuid, earlier, key]),
            [key, earlier], "never the contentID being published, and the file-name id once")
        XCTAssertEqual(CatalogContentID.replacementCandidates(publishing: key, fileName: name, recordedForFile: []), [])
    }

    // MARK: - The node's refusals

    func testTheUningestedPayloadMatcherGivesTheHashTheNodeNamed() {
        let hash = CatalogFixtures.hashA
        func missing(_ status: Int, _ message: String) -> String? {
            CatalogContentID.nodeUningestedPayload(status: status, message: message)
        }
        XCTAssertEqual(missing(422, "payload \(hash) is not ingested"), hash)
        XCTAssertNil(missing(404, "payload \(hash) is not ingested"), "only a 422")
        XCTAssertNil(missing(403, "payload \(hash) is not ingested"))
        XCTAssertNil(missing(422, "payload  is not ingested"), "no hash")
        XCTAssertNil(missing(422, "payload is not ingested"))
        XCTAssertNil(missing(422, "entry \(hash) is not its recording's policy ID"), "the other refusal of one entry")
        XCTAssertNil(missing(422, "invalid bundle: pointer"))
        XCTAssertNil(missing(422, ""))
        let body = Data(#"{"error": "payload \#(hash) is not ingested"}"#.utf8)
        guard case .httpFailure(let status, let message) = CatalogTagService.failure(422, body) else { return XCTFail("no failure") }
        XCTAssertEqual(missing(status, message), hash)
    }

    func testTheNodeRefusalMatcherTakesOnlyThePolicyIDRefusals() {
        let uuid = Self.fixturePolicyUUID
        func refused(_ status: Int, _ message: String) -> String? {
            CatalogContentID.nodeRefusedEntry(status: status, message: message)
        }
        // It gives the entry the node named, as the node wrote it.
        XCTAssertEqual(refused(422, "entry \(uuid) is not its recording's policy ID"), uuid)
        XCTAssertEqual(refused(422, "entry \(uuid): a policy ID's version is 1"), uuid)
        XCTAssertEqual(refused(422, "entry \(uuid.uppercased()) is not its recording's policy ID"), uuid.uppercased(),
                       "an uppercase contentID, which the node refuses with these words")
        XCTAssertNil(refused(409, "entry \(uuid) is not its recording's policy ID"), "only a 422")
        XCTAssertNil(refused(403, "entry \(uuid): a policy ID's version is 1"))
        XCTAssertNil(refused(403, "recording belongs to another account"), "another account's file is a 403")
        XCTAssertNil(refused(422, "invalid bundle: credential unknown"))
        XCTAssertEqual(refused(422, "entry a:b: a policy ID's version is 1"), "a:b", "a contentID with a colon of its own")
        XCTAssertNil(refused(422, "payload \(CatalogFixtures.hashA) is not ingested"), "another refusal of the same PUT")
        XCTAssertNil(refused(422, "is not its recording's policy ID"))
        XCTAssertNil(refused(422, "entry  is not its recording's policy ID"), "no contentID")
        XCTAssertNil(refused(422, "entry : a policy ID's version is 1"))
        XCTAssertNil(refused(422, ""))

        // The node's own body, as the service reads it: `{"error": …}` and nothing else.
        let body = Data(#"{"error": "entry \#(uuid) is not its recording's policy ID"}"#.utf8)
        guard case .httpFailure(let status, let message) = CatalogTagService.failure(422, body) else { return XCTFail("no failure") }
        XCTAssertEqual(refused(status, message), uuid)
        // Another account's file is the node's 403, read by the contentIDs it names, never by this matcher.
        let owned = Data(#"{"error": "recording belongs to another account", "contentIDs": ["\#(uuid)"]}"#.utf8)
        XCTAssertEqual(CatalogTagService.failure(403, owned), .recordingOwnedByAnotherAccount(contentIDs: [uuid]))
    }

    func testTheUnstoredManifestMatcherGivesTheHashTheNodeNamed() {
        let hash = CatalogFixtures.hashA
        func missing(_ status: Int, _ message: String) -> String? {
            CatalogContentID.nodeUnstoredManifest(status: status, message: message)
        }
        XCTAssertEqual(missing(422, "payload \(hash) manifest is not stored"), hash)
        XCTAssertNil(missing(403, "payload \(hash) manifest is not stored"), "only a 422")
        XCTAssertNil(missing(422, "payload  manifest is not stored"), "no hash")
        XCTAssertEqual(missing(422, "payload \(hash) manifest is unreadable"), hash, "a push writes the manifest again")
        XCTAssertNil(missing(403, "payload \(hash) manifest is unreadable"), "only a 422")
        XCTAssertNil(missing(422, "payload  manifest is unreadable"), "no hash")
        XCTAssertNil(missing(422, "payload \(hash) manifest is unreadable."), "the whole message")
        XCTAssertNil(missing(422, "payload \(hash) is not ingested"))
        XCTAssertNil(missing(422, "recording has no owner: push it again"))
        // Each matcher takes its own refusal only.
        XCTAssertNil(CatalogContentID.nodeUningestedPayload(status: 422, message: "payload \(hash) manifest is not stored"))
        XCTAssertNil(CatalogContentID.nodeRefusedEntry(status: 422, message: "payload \(hash) manifest is not stored"))
    }

    func testTheOwnerRefusalsKeepTheContentIDsTheNodeNames() {
        func failure(_ status: Int, _ json: String) -> CatalogTagError { CatalogTagService.failure(status, Data(json.utf8)) }
        XCTAssertEqual(failure(403, #"{"error":"recording belongs to another account","contentIDs":["rec-a","rec-b"]}"#),
                       .recordingOwnedByAnotherAccount(contentIDs: ["rec-a", "rec-b"]))
        XCTAssertEqual(failure(422, #"{"error":"recording has no owner: push it again","contentIDs":["rec-a"]}"#),
                       .recordingHasNoOwner(contentIDs: ["rec-a"]))
        // A body without the list names nothing.
        XCTAssertEqual(failure(403, #"{"error":"recording belongs to another account"}"#),
                       .recordingOwnedByAnotherAccount(contentIDs: []))
        // The status and the text both count; any other answer is the plain failure it was.
        XCTAssertEqual(failure(422, #"{"error":"recording belongs to another account","contentIDs":["rec-a"]}"#),
                       .httpFailure(422, "recording belongs to another account"))
        XCTAssertEqual(failure(403, #"{"error":"recording has no owner: push it again","contentIDs":["rec-a"]}"#),
                       .httpFailure(403, "recording has no owner: push it again"))
        XCTAssertEqual(failure(403, #"{"error":"content is blocked"}"#), .httpFailure(403, "content is blocked"))
        XCTAssertEqual(failure(404, ""), .httpFailure(404, ""), "the session route's empty 404")
    }
}

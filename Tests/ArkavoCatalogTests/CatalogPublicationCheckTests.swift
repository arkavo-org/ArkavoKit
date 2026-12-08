import Foundation
import Testing
import ZIPFoundation
@testable import ArkavoCatalog

/// The checks before a publish: the node's envelope checks (#39), and the metadata checks it no longer runs, mirrored from
/// tdf-iroh-s3's `catalog_metadata.rs` tests, on the metadata TDFs inside the entries. Plus the design's own rules: fresh
/// policy uuids, and an envelope with no dissemination list.
struct CatalogPublicationCheckTests {
    static let kas = "https://platform.arkavo.net/kas"
    static let campaign = "https://patreon.arkavo.com/attr/campaign/value/12345678"
    static let other = "https://patreon.arkavo.com/attr/campaign/value/99"
    /// A Policy ID: `0b0e6f7c-0000-4000-8000-` then `n` as 12 lowercase hex digits.
    static func id(_ n: Int) -> String { "0b0e6f7c-0000-4000-8000-" + String(format: "%012x", n) }
    static let envelopeID = id(0xE0)

    static func manifest(_ policy: Any, kas: [String] = [kas], mimeType: String? = CatalogEntryMetadata.mimeType) -> Data {
        let policyJSON = try! JSONSerialization.data(withJSONObject: policy)
        var payload: [String: Any] = ["type": "reference", "url": "0.payload", "protocol": "zip", "isEncrypted": true]
        payload["mimeType"] = mimeType
        let manifest: [String: Any] = [
            "payload": payload,
            "encryptionInformation": [
                "type": "split",
                "policy": policyJSON.base64EncodedString(),
                "keyAccess": kas.map { ["type": "wrapped", "url": $0, "protocol": "kas", "wrappedKey": "AAAA"] },
                "method": ["algorithm": "AES-256-GCM", "isStreamable": true, "iv": ""],
            ] as [String: Any],
        ]
        return try! JSONSerialization.data(withJSONObject: manifest)
    }

    static func recordingPolicy(uuid: Any = "0b0e6f7c-0000-4000-8000-000000000001",
                                attributes: Any = [["attribute": campaign]]) -> [String: Any] {
        ["uuid": uuid, "body": ["dataAttributes": attributes, "dissem": [String]()],
         "arkavo:classification": "general"]
    }

    static func metadataPolicy(uuid: Any = "0b0e6f7c-0000-4000-8000-000000000002",
                               attributes: Any = [["attribute": campaign]]) -> [String: Any] {
        ["uuid": uuid, "body": ["dataAttributes": attributes, "dissem": [String]()]]
    }

    static func read(_ data: Data) -> CatalogTDFManifest { CatalogTDFManifest(manifestJSON: data)! }

    static func check(_ metadata: Data, recording: Data = manifest(recordingPolicy(), mimeType: "video/mp4"))
        -> CatalogMetadataRefusal? {
        do {
            try CatalogPublicationCheck.check(metadata: read(metadata), recording: read(recording))
            return nil
        } catch {
            return error
        }
    }

    @Test func theSamePolicyAndKASFit() {
        #expect(Self.check(Self.manifest(Self.metadataPolicy())) == nil)
    }

    @Test func onlyUUIDAndBodyAreAllowed() {
        for key in ["arkavo:classification", "arkavo:components", "extra"] {
            var policy = Self.metadataPolicy()
            policy[key] = "x"
            #expect(Self.check(Self.manifest(policy)) == .extraPolicyKeys, "\(key)")
        }
        for key in ["uuid", "body"] {
            var policy = Self.metadataPolicy()
            policy[key] = nil
            #expect(Self.check(Self.manifest(policy)) == .extraPolicyKeys, "\(key)")
        }
    }

    static var notPolicyIDs: [Any] { [
        "", 7, NSNull(), "m", "0b0e6f7c00004000800000000000000002", "{0b0e6f7c-0000-4000-8000-000000000002}",
        "urn:uuid:0b0e6f7c-0000-4000-8000-000000000002", "0b0e6f7c-0000-4000-8000-00000000000g",
        " 0b0e6f7c-0000-4000-8000-000000000002", "0b0e6f7c-0000-4000-8000-00000000000\u{FF41}",
    ] }

    @Test func thePolicyIDIsUUIDShaped() {
        for id in Self.notPolicyIDs {
            #expect(Self.check(Self.manifest(Self.metadataPolicy(uuid: id))) == .noPolicyID, "\(id)")
        }
    }

    @Test func aPolicyIDIsReadInEitherCaseAndLowercased() {
        for id in [Self.id(0xAB), Self.id(0xAB).uppercased(), "0b0e6f7c-0000-4000-8000-0000000000Ab"] {
            #expect(Self.read(Self.manifest(Self.metadataPolicy(uuid: id))).policyID == Self.id(0xAB), "\(id)")
        }
        #expect(Self.check(Self.manifest(Self.metadataPolicy(uuid: Self.id(2).uppercased()))) == nil)
    }

    @Test func metadataMustHaveTheCatalogEntryType() {
        for mimeType: String? in ["application/octet-stream", "application/json", "", nil] {
            #expect(Self.check(Self.manifest(Self.metadataPolicy(), mimeType: mimeType)) == .notCatalogMetadata)
        }
    }

    @Test func attributesCompareAsSetsOfWholeValues() {
        let two = { (a: String, b: String) in [["attribute": a], ["attribute": b]] }
        let recording = Self.manifest(Self.metadataPolicy(uuid: Self.id(1), attributes: two(Self.campaign, Self.other)))
        #expect(Self.check(Self.manifest(Self.metadataPolicy(attributes: two(Self.other, Self.campaign))),
                           recording: recording) == nil)
        let repeated = [["attribute": Self.other], ["attribute": Self.campaign], ["attribute": Self.other]]
        #expect(Self.check(Self.manifest(Self.metadataPolicy(attributes: repeated)), recording: recording) == nil)
        let mismatches: [Any] = [
            [["attribute": Self.campaign]],
            [[String: String]](),
            two(Self.campaign, "https://patreon.arkavo.com/attr/campaign/value/7"),
            [["attribute": Self.campaign, "isDefault": true] as [String: Any], ["attribute": Self.other]],
            "x",
        ]
        for attributes in mismatches {
            #expect(Self.check(Self.manifest(Self.metadataPolicy(attributes: attributes)), recording: recording)
                == .policyMismatch, "\(attributes)")
        }
    }

    @Test func absentNullAndEmptyListsAreTheSame() {
        let empty = Self.manifest(["uuid": Self.id(1), "body": ["dataAttributes": [String](), "dissem": [String]()]])
        for body: Any in [["dataAttributes": NSNull()], [String: Any](), "not an object"] {
            #expect(Self.check(Self.manifest(["uuid": Self.id(3), "body": body]), recording: empty) == nil, "\(body)")
        }
        #expect(Self.check(Self.manifest(["uuid": Self.id(3), "body": [String: Any]()])) == .policyMismatch)
    }

    @Test func theDisseminationListMustMatch() {
        var policy = Self.metadataPolicy()
        policy["body"] = ["dataAttributes": [["attribute": Self.campaign]], "dissem": ["someone@example.com"]]
        #expect(Self.check(Self.manifest(policy)) == .policyMismatch)
    }

    @Test func theKASURLsMustMatchAsASet() {
        let recording = Self.manifest(Self.recordingPolicy(), kas: [Self.kas, "https://kas.example.com"])
        #expect(Self.check(Self.manifest(Self.metadataPolicy(), kas: ["https://kas.example.com", Self.kas]),
                           recording: recording) == nil)
        #expect(Self.check(Self.manifest(Self.metadataPolicy(), kas: [Self.kas]), recording: recording) == .policyMismatch)
        #expect(Self.check(Self.manifest(Self.metadataPolicy(), kas: ["https://other.example.com"])) == .policyMismatch)
    }

    @Test func metadataNeverReusesTheRecordingsPolicyID() {
        let id = "0b0e6f7c-0000-4000-8000-000000000001"
        #expect(Self.check(Self.manifest(Self.metadataPolicy(uuid: id))) == .reusesRecordingPolicyID)
        // Case variants are one Policy ID.
        #expect(Self.check(Self.manifest(Self.metadataPolicy(uuid: id.uppercased()))) == .reusesRecordingPolicyID)
        #expect(Self.check(Self.manifest(Self.metadataPolicy(uuid: id)),
                           recording: Self.manifest(Self.recordingPolicy(uuid: id.uppercased()), mimeType: "video/mp4"))
            == .reusesRecordingPolicyID)
    }

    @Test func unreadableManifestsAreRefused() {
        #expect(CatalogTDFManifest(manifestJSON: Data("{}".utf8)) == nil)
        #expect(CatalogTDFManifest(manifestJSON: Data(#"{"encryptionInformation":{"policy":"!!","keyAccess":[]}}"#.utf8))
            == nil)
        let notObject = Data("[1]".utf8).base64EncodedString()
        #expect(CatalogTDFManifest(manifestJSON: Data(#"{"encryptionInformation":{"policy":"\#(notObject)","keyAccess":[]}}"#.utf8)) == nil)
        let policy = Data(#"{"uuid":"u","body":{}}"#.utf8).base64EncodedString()
        #expect(CatalogTDFManifest(manifestJSON: Data(#"{"encryptionInformation":{"policy":"\#(policy)","keyAccess":[{"type":"wrapped"}]}}"#.utf8)) == nil)
        #expect(CatalogTDFManifest(manifestJSON: Data(#"{"encryptionInformation":{"policy":"\#(policy)","keyAccess":[]}}"#.utf8)) != nil)
    }

    /// A policy every reader reads the same way: no member repeated in any object, and no other spelling of `uuid`.
    @Test func anAmbiguousPolicyIsUnreadable() {
        func manifest(_ policy: String) -> CatalogTDFManifest? {
            let encoded = Data(policy.utf8).base64EncodedString()
            return CatalogTDFManifest(manifestJSON: Data(#"{"encryptionInformation":{"policy":"\#(encoded)","keyAccess":[]}}"#.utf8))
        }
        let a = Self.id(0xA), b = Self.id(0xB)
        #expect(manifest(#"{"uuid":"\#(a)","uuid":"\#(b)"}"#) == nil)
        #expect(manifest(#"{"uuid":"\#(a)","body":{"dissem":[],"dissem":["x"]}}"#) == nil)
        for variant in ["UUID", "Uuid", "uUiD"] {
            #expect(manifest(#"{"uuid":"\#(a)","\#(variant)":"\#(b)"}"#) == nil)
            #expect(manifest(#"{"\#(variant)":"\#(b)","uuid":"\#(a)"}"#) == nil)
            #expect(manifest(#"{"\#(variant)":"\#(b)","body":{}}"#) == nil)
        }
        // Below the top, and names that only resemble it, are not the Policy ID.
        let nested = manifest(#"{"uuid":"\#(a)","body":{"UUID":"x","dataAttributes":[{"Uuid":1}]},"uuids":[],"uid":0}"#)
        #expect(nested?.policyID == a)
    }

    @Test func aManifestPrintsNothingOfItsPolicy() {
        let manifest = Self.read(Self.manifest(Self.metadataPolicy()))
        #expect(String(describing: manifest) == "TDF manifest")
        #expect(String(reflecting: manifest) == "TDF manifest")
    }

    // MARK: The envelope

    static func envelope(attributes: Any = [["attribute": campaign]], uuid: Any = envelopeID,
                         dissem: Any = [String](), extra: [String: Any] = [:],
                         mimeType: String? = CatalogEnvelope.mimeType, kas: [String] = [kas]) -> Data {
        var policy: [String: Any] = ["uuid": uuid, "body": ["dataAttributes": attributes, "dissem": dissem]]
        policy.merge(extra) { $1 }
        return manifest(policy, kas: kas, mimeType: mimeType)
    }

    static func checkEnvelope(_ data: Data, owner: String = "owner") -> CatalogEnvelopeRefusal? {
        do {
            try CatalogPublicationCheck.check(envelope: read(data), owner: owner)
            return nil
        } catch {
            return error
        }
    }

    @Test func anEnvelopeWithOneCampaignAttributeFits() {
        #expect(Self.checkEnvelope(Self.envelope()) == nil)
        let uuid = "0715eaff-1c2d-4e5f-8a9b-0c1d2e3f4a5b"
        let creator = [["attribute": "https://arkavo.net/attr/creator/value/\(uuid)"]]
        #expect(Self.checkEnvelope(Self.envelope(attributes: creator), owner: uuid) == nil)
        let purchase = [["attribute": "https://arkavo.net/attr/purchase/value/\(uuid)"]]
        #expect(Self.checkEnvelope(Self.envelope(attributes: purchase), owner: uuid) == nil)
        #expect(Self.checkEnvelope(Self.envelope(attributes: purchase), owner: "owner") == .attribute)
        let official = [["attribute": "https://arkavo.net/attr/official/value/\(uuid)"]]
        #expect(Self.checkEnvelope(Self.envelope(attributes: official), owner: uuid) == nil)
        #expect(Self.checkEnvelope(Self.envelope(attributes: official), owner: "owner") == .attribute)
        #expect(Self.checkEnvelope(Self.envelope(attributes: official), owner: "1715eaff-1c2d-4e5f-8a9b-0c1d2e3f4a5b")
            == .attribute)
        let officialUppercase = [["attribute": "https://arkavo.net/attr/official/value/\(uuid.uppercased())"]]
        #expect(Self.checkEnvelope(Self.envelope(attributes: officialUppercase), owner: uuid) == .attribute)
        #expect(Self.checkEnvelope(Self.envelope(attributes: official), owner: uuid.uppercased()) == .attribute)
        #expect(Self.checkEnvelope(Self.envelope(attributes: [["attribute": "https://arkavo.net/attr/creator/value/arkavo:\(uuid)"]]),
                                   owner: "arkavo:\(uuid)") == .attribute)
        #expect(Self.checkEnvelope(Self.envelope(attributes: [["attribute": "https://patreon.arkavo.com/attr/campaign/value/a1"]]))
            == .attribute)
    }

    @Test func theEnvelopeMustHaveTheCatalogType() {
        for mimeType: String? in [CatalogEntryMetadata.mimeType, "application/json", "", nil] {
            #expect(Self.checkEnvelope(Self.envelope(mimeType: mimeType)) == .notACatalog, "\(String(describing: mimeType))")
        }
    }

    @Test func theEnvelopePolicyHasOnlyUUIDAndBody() {
        #expect(Self.checkEnvelope(Self.envelope(extra: ["arkavo:classification": "general"])) == .extraPolicyKeys)
        let noUUID = Self.manifest(["body": ["dataAttributes": [["attribute": Self.campaign]]]],
                                   mimeType: CatalogEnvelope.mimeType)
        #expect(Self.checkEnvelope(noUUID) == .extraPolicyKeys)
        for id in Self.notPolicyIDs {
            #expect(Self.checkEnvelope(Self.envelope(uuid: id)) == .noPolicyID, "\(id)")
        }
        #expect(Self.checkEnvelope(Self.envelope(uuid: Self.envelopeID.uppercased())) == nil)
    }

    @Test func theEnvelopeHasExactlyOneAttributeOfItsOwner() {
        let refused: [Any] = [
            [[String: String]](),
            [["attribute": Self.campaign], ["attribute": Self.other]],
            [["attribute": Self.campaign], ["attribute": "https://arkavo.net/attr/creator/value/owner"]],
            [["attribute": "https://arkavo.net/attr/purchase/value/someone-else"]],
            [["attribute": "https://arkavo.net/attr/official/value/someone-else"]],
            [["attribute": "https://patreon.arkavo.com/attr/tier/value/1"]],
            [["attribute": "https://arkavo.net/attr/creator/value/someone-else"]],
            [["name": Self.campaign]],
            [Self.campaign],
            "x",
        ]
        for attributes in refused {
            #expect(Self.checkEnvelope(Self.envelope(attributes: attributes)) == .attribute, "\(attributes)")
        }
    }

    @Test func theEnvelopeIsDisseminatedToNoOne() {
        #expect(Self.checkEnvelope(Self.envelope(dissem: ["someone@example.com"])) == .dissemination)
        #expect(Self.checkEnvelope(Self.envelope(dissem: "x")) == .dissemination)
        #expect(Self.checkEnvelope(Self.envelope(dissem: NSNull())) == nil)
    }

    // MARK: A whole catalog

    /// A ZTDF archive holding `manifest` as `name`, and a payload.
    static func ztdf(_ manifest: Data, name: String = "manifest.json") -> Data {
        let archive = try! Archive(accessMode: .create)
        for (path, bytes) in [(name, manifest), ("0.payload", Data(repeating: 1, count: 32))] {
            try! archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { position, size in
                bytes.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return archive.data!
    }

    static func catalog(_ count: Int, metadataIDs: [String]? = nil, metadata: [Int: Data] = [:], owner: String = "owner",
                        attributes: Any = [["attribute": campaign]]) -> CreatorCatalog {
        CreatorCatalog(owner: owner, entries: (0..<count).map { index in
            CreatorCatalog.Entry(contentID: "rec-\(index)", version: 1, payloadHash: CreatorCatalogTests.hex(index),
                                 payloadSize: 1, metadata: metadata[index]
                                     ?? ztdf(manifest(metadataPolicy(uuid: metadataIDs?[index] ?? id(0x200 + index),
                                                                     attributes: attributes))))
        })
    }

    static func recordings(_ count: Int, attributes: Any = [["attribute": campaign]]) -> [String: Data] {
        var recordings: [String: Data] = [:]
        for index in 0..<count {
            recordings[CreatorCatalogTests.hex(index)] = manifest(recordingPolicy(uuid: id(0x100 + index),
                                                                                  attributes: attributes),
                                                                  mimeType: "video/mp4")
        }
        return recordings
    }

    static func checkCatalog(_ catalog: CreatorCatalog, envelope: Data = envelope(),
                             recordings: [String: Data]? = nil) throws(CatalogPublicationError) {
        try CatalogPublicationCheck.check(catalog, envelope: envelope,
                                          recordings: recordings ?? Self.recordings(catalog.entries.count))
    }

    @Test func aCatalogWhoseTDFsFitPasses() {
        #expect(throws: Never.self) { try Self.checkCatalog(Self.catalog(3)) }
        #expect(throws: Never.self) { try Self.checkCatalog(Self.catalog(0)) }
    }

    @Test func theLegacyManifestNameIsRead() {
        let legacy = Self.ztdf(Self.manifest(Self.metadataPolicy(uuid: Self.id(3))), name: "0.manifest.json")
        #expect(throws: Never.self) { try Self.checkCatalog(Self.catalog(1, metadata: [0: legacy])) }
    }

    @Test func theEnvelopeIsCheckedFirst() {
        #expect(throws: CatalogPublicationError.unreadableEnvelope) {
            try Self.checkCatalog(Self.catalog(3), envelope: Data("{}".utf8))
        }
        #expect(throws: CatalogPublicationError.envelope(.notACatalog)) {
            try Self.checkCatalog(Self.catalog(3), envelope: Self.envelope(mimeType: "application/json"), recordings: [:])
        }
    }

    @Test func everyRecordingCarriesTheEnvelopeAttribute() {
        var recordings = Self.recordings(3)
        recordings[CreatorCatalogTests.hex(2)] = Self.manifest(
            ["uuid": Self.id(0x102), "body": ["dataAttributes": [["attribute": Self.other]], "dissem": [String]()]],
            mimeType: "video/mp4")
        let otherMetadata = Self.ztdf(Self.manifest(Self.metadataPolicy(uuid: Self.id(0x202),
                                                                        attributes: [["attribute": Self.other]])))
        #expect(throws: CatalogPublicationError.lacksCatalogAttribute(2)) {
            try Self.checkCatalog(Self.catalog(3, metadata: [2: otherMetadata]), recordings: recordings)
        }
        let withExtraKey = [["attribute": Self.campaign, "displayName": "Campaign"]]
        recordings = Self.recordings(1)
        recordings[CreatorCatalogTests.hex(0)] = Self.manifest(
            ["uuid": Self.id(0x100), "body": ["dataAttributes": withExtraKey, "dissem": [String]()]], mimeType: "video/mp4")
        let metadata = Self.ztdf(Self.manifest(Self.metadataPolicy(attributes: withExtraKey)))
        #expect(throws: Never.self) { try Self.checkCatalog(Self.catalog(1, metadata: [0: metadata]), recordings: recordings) }
    }

    /// A catalog sealed under its owner's official value: every recording, and its metadata, must carry that value.
    @Test func anOfficialCatalogsRecordingsCarryTheOfficialValue() {
        let owner = "0715eaff-1c2d-4e5f-8a9b-0c1d2e3f4a5b"
        let official = [["attribute": CatalogEnvelope.officialAttribute(subject: owner)]]
        let envelope = Self.envelope(attributes: official)
        #expect(throws: Never.self) {
            try Self.checkCatalog(Self.catalog(3, owner: owner, attributes: official), envelope: envelope,
                                  recordings: Self.recordings(3, attributes: official))
        }
        // Recordings and metadata that carry another value, such as the campaign's, don't fit it.
        #expect(throws: CatalogPublicationError.lacksCatalogAttribute(0)) {
            try Self.checkCatalog(Self.catalog(3, owner: owner), envelope: envelope, recordings: Self.recordings(3))
        }
        var recordings = Self.recordings(3, attributes: official)
        recordings[CreatorCatalogTests.hex(1)] = Self.manifest(Self.recordingPolicy(uuid: Self.id(0x101)), mimeType: "video/mp4")
        let campaignMetadata = Self.ztdf(Self.manifest(Self.metadataPolicy(uuid: Self.id(0x201))))
        #expect(throws: CatalogPublicationError.lacksCatalogAttribute(1)) {
            try Self.checkCatalog(Self.catalog(3, metadata: [1: campaignMetadata], owner: owner, attributes: official),
                                  envelope: envelope, recordings: recordings)
        }
        // Another account's catalog can't be sealed under this owner's official value.
        #expect(throws: CatalogPublicationError.envelope(.attribute)) {
            try Self.checkCatalog(Self.catalog(3, owner: "1715eaff-1c2d-4e5f-8a9b-0c1d2e3f4a5b", attributes: official),
                                  envelope: envelope, recordings: Self.recordings(3, attributes: official))
        }
    }

    @Test func theEnvelopesKASIsNotComparedWithTheRecordings() {
        #expect(throws: Never.self) {
            try Self.checkCatalog(Self.catalog(2), envelope: Self.envelope(kas: ["https://kas.example.com"]))
        }
    }

    @Test func aRepeatedMetadataPolicyIDNamesBothEntries() {
        #expect(throws: CatalogPublicationError.duplicatePolicyID(2, first: 0)) {
            try Self.checkCatalog(Self.catalog(3, metadataIDs: [Self.id(0xA), Self.id(0xB), Self.id(0xA)]))
        }
        #expect(throws: CatalogPublicationError.reusesEnvelopePolicyID(1)) {
            try Self.checkCatalog(Self.catalog(3, metadataIDs: [Self.id(0xA), Self.envelopeID, Self.id(0xC)]))
        }
        // Case variants are one Policy ID.
        #expect(throws: CatalogPublicationError.duplicatePolicyID(2, first: 0)) {
            try Self.checkCatalog(Self.catalog(3, metadataIDs: [Self.id(0xA), Self.id(0xB), Self.id(0xA).uppercased()]))
        }
        #expect(throws: CatalogPublicationError.reusesEnvelopePolicyID(1)) {
            try Self.checkCatalog(Self.catalog(2, metadataIDs: [Self.id(0xA), Self.envelopeID.uppercased()]))
        }
    }

    /// A catalog of one entry listing `contentID` at `version` for recording 0, whose Policy ID is `id(0x100)`.
    static func policyIDCatalog(_ contentID: String, version: UInt64 = 1) -> CreatorCatalog {
        CreatorCatalog(owner: "owner", entries: [CreatorCatalog.Entry(
            contentID: contentID, version: version, payloadHash: CreatorCatalogTests.hex(0), payloadSize: 1,
            metadata: ztdf(manifest(metadataPolicy(uuid: id(0x200)))))])
    }

    @Test func aPolicyIDContentIDIsItsRecordingsPolicyIDAtVersionOne() {
        let policyID = Self.id(0x100)
        #expect(throws: Never.self) { try Self.checkCatalog(Self.policyIDCatalog(policyID)) }
        // The manifest's uuid is read in either case and lowercased; the contentID is compared as written.
        var upperManifest = Self.recordings(1)
        upperManifest[CreatorCatalogTests.hex(0)] = Self.manifest(Self.recordingPolicy(uuid: policyID.uppercased()),
                                                                  mimeType: "video/mp4")
        #expect(throws: Never.self) { try Self.checkCatalog(Self.policyIDCatalog(policyID), recordings: upperManifest) }
        #expect(throws: CatalogPublicationError.policyIDVersion(0)) {
            try Self.checkCatalog(Self.policyIDCatalog(policyID, version: 2))
        }
        for contentID in [policyID.uppercased(), Self.id(0x101), "00000000-0000-0000-0000-000000000000"] {
            #expect(throws: CatalogPublicationError.contentIDNotPolicyID(0), "\(contentID)") {
                try Self.checkCatalog(Self.policyIDCatalog(contentID))
            }
        }
        // Both faults: the version is checked first, as the node does.
        #expect(throws: CatalogPublicationError.policyIDVersion(0)) {
            try Self.checkCatalog(Self.policyIDCatalog(Self.id(0x101), version: 2))
        }
        // Other contentIDs are not compared with the policy, at any version.
        for contentID in ["rec-0", "rec-2b9c4f1e0d8a4c7f9e1d3b5a6c8f0e2d", "6a1d2c3b4e5f4a6b8c7d9e0f1a2b3c4d"] {
            #expect(throws: Never.self) { try Self.checkCatalog(Self.policyIDCatalog(contentID, version: 7)) }
        }
    }

    @Test func aNewFileUnderAListedPolicyIDTakesVersionTwoWhichIsRefused() throws {
        let policyID = Self.id(0x100)
        let catalog = Self.policyIDCatalog(policyID)
        let version = try #require(catalog.version(forPublishing: policyID, payloadHash: CreatorCatalogTests.hex(9)))
        #expect(version == 2)
        #expect(catalog.version(forPublishing: policyID, payloadHash: CreatorCatalogTests.hex(0)) == 1)
        #expect(throws: CatalogPublicationError.policyIDVersion(0)) {
            try Self.checkCatalog(Self.policyIDCatalog(policyID, version: version))
        }
    }

    @Test func everyRecordingHasAPolicyID() {
        for id in Self.notPolicyIDs {
            var recordings = Self.recordings(3)
            recordings[CreatorCatalogTests.hex(1)] = Self.manifest(Self.recordingPolicy(uuid: id), mimeType: "video/mp4")
            #expect(throws: CatalogPublicationError.recordingPolicyID(1), "\(id)") {
                try Self.checkCatalog(Self.catalog(3), recordings: recordings)
            }
        }
        var recordings = Self.recordings(1)
        recordings[CreatorCatalogTests.hex(0)] = Self.manifest(
            Self.recordingPolicy(uuid: Self.id(0x100).uppercased()), mimeType: "video/mp4")
        #expect(throws: Never.self) { try Self.checkCatalog(Self.catalog(1), recordings: recordings) }
    }

    @Test func aRefusalNamesItsEntry() {
        let untyped = Self.ztdf(Self.manifest(Self.metadataPolicy(), mimeType: "application/json"))
        #expect(throws: CatalogPublicationError.metadata(1, .notCatalogMetadata)) {
            try Self.checkCatalog(Self.catalog(3, metadata: [1: untyped]))
        }
    }

    @Test func missingAndUnreadableManifestsNameTheirEntry() {
        var recordings = Self.recordings(2)
        recordings[CreatorCatalogTests.hex(1)] = nil
        #expect(throws: CatalogPublicationError.missingManifest(1)) {
            try Self.checkCatalog(Self.catalog(2), recordings: recordings)
        }
        recordings = Self.recordings(2)
        recordings[CreatorCatalogTests.hex(1)] = Data("{}".utf8)
        #expect(throws: CatalogPublicationError.unreadableManifest(1)) {
            try Self.checkCatalog(Self.catalog(2), recordings: recordings)
        }
        // The metadata isn't a ZTDF, has no manifest, or its manifest is not one.
        for metadata in [Data("not a zip".utf8), Self.ztdf(Data("{}".utf8)), Self.ztdf(Self.manifest(Self.metadataPolicy()),
                                                                                     name: "other.json")] {
            #expect(throws: CatalogPublicationError.unreadableManifest(0)) {
                try Self.checkCatalog(Self.catalog(2, metadata: [0: metadata]))
            }
        }
    }

    @Test func strictJSONTreatsCanonicallyEquivalentStringsAsByteDistinct() throws {
        let parsed = try #require(StrictJSON.parse(Data(#"{"K":1,"\u212A":2}"#.utf8))?.object)
        #expect(parsed.count == 2)
        #expect(parsed["K"] == .number("1"))
        #expect(parsed["\u{212A}"] == .number("2"))
        #expect(StrictJSON.string("K") != StrictJSON.string("\u{212A}"))
        #expect(StrictJSON.string("\u{00E9}") != StrictJSON.string("e\u{0301}"))
    }

    @Test func publicationCheckUsesUTF8ByteEqualityForKASPolicyAndPolicyIDs() {
        let recKAS = Self.manifest(Self.recordingPolicy(), kas: ["https://kas.example.com/K"], mimeType: "video/mp4")
        let metaKAS = Self.manifest(Self.metadataPolicy(), kas: ["https://kas.example.com/\u{212A}"])
        #expect(Self.check(metaKAS, recording: recKAS) == .policyMismatch)

        let nfcAttr = [["attribute": "https://patreon.arkavo.com/attr/campaign/value/\u{00E9}"]]
        let nfdAttr = [["attribute": "https://patreon.arkavo.com/attr/campaign/value/e\u{0301}"]]
        let recAttr = Self.manifest(["uuid": Self.id(1), "body": ["dataAttributes": nfcAttr, "dissem": [String]()]], mimeType: "video/mp4")
        let metaAttr = Self.manifest(Self.metadataPolicy(attributes: nfdAttr))
        #expect(Self.check(metaAttr, recording: recAttr) == .policyMismatch)

        // A Policy ID is ASCII: a look-alike letter that lowercases to a hex digit's look-alike is no Policy ID, and the
        // ASCII one stays distinct from it.
        let lookAlike = "0b0e6f7c-0000-4000-8000-00000000000\u{FF21}" // FULLWIDTH LATIN CAPITAL LETTER A
        #expect(throws: CatalogPublicationError.metadata(1, .noPolicyID)) {
            try Self.checkCatalog(Self.catalog(2, metadataIDs: [Self.id(0xA), lookAlike]))
        }
    }
}

import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// The obsolete-crypto condition: how a manifest's key wrap is read, which catalog entries are marked, and which catalog
/// changes `CatalogPublishGate` lets through while any entry is marked. Pure and offline.
final class CatalogItemConditionsTests: XCTestCase {
    func testKeyWrapOfManifests() throws {
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: CatalogFixtures.recordingManifest), .postQuantum)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: CatalogFixtures.rsaRecordingManifest), .obsolete)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: try FairPlayV2Fixtures.manifestData()), .obsolete)   // profile v2
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: CatalogFixtures.recordingManifest(attributes: [], kasURLs: ["a", "b"],
                       keyAccessType: "ec-wrapped")), .obsolete)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: Self.manifest(keyAccessTypes: ["mlkem-wrapped", "wrapped"])), .obsolete)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: Self.manifest(keyAccessTypes: [])), .unreadable)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: Data("{}".utf8)), .unreadable)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: Data("not json".utf8)), .unreadable)
    }

    func testAManifestThatRepeatsAKeyIsUnreadable() {
        // A parser that keeps the first of two equal keys and one that keeps the last would read different key wraps.
        for types in [#""type":"mlkem-wrapped","type":"wrapped""#, #""type":"wrapped","type":"mlkem-wrapped""#] {
            let manifest = Data(#"{"encryptionInformation":{"keyAccess":[{\#(types)}]}}"#.utf8)
            XCTAssertEqual(TDFKeyWrap.of(manifestJSON: manifest), .unreadable, types)
        }
        let repeatedKeyAccess = Data(
            #"{"encryptionInformation":{"keyAccess":[{"type":"wrapped"}],"keyAccess":[{"type":"mlkem-wrapped"}]}}"#.utf8)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: repeatedKeyAccess), .unreadable)
        XCTAssertEqual(TDFKeyWrap.of(manifestJSON: Data(#"{"encryptionInformation":{"keyAccess":[{"type":"mlkem-wrapped"}]}}"#.utf8)),
                       .postQuantum, "one of each key reads as before")
    }

    // MARK: - Keeping the listed archive's manifest before a re-protect

    /// A store in a fresh temporary directory, removed after the test.
    private func store() -> CatalogManifestDirectory { CatalogFixtures.manifestStore(for: self) }

    private let archive = URL(fileURLWithPath: "/recordings/a.tdf")
    private let listedHash = String(repeating: "71", count: 32)
    private let otherHash = String(repeating: "70", count: 32)

    func testReprotectKeepsTheListedArchivesManifestOnlyWhenItsHashIsTheListedPayload() {
        var hashed: [URL] = []
        let rsa = CatalogFixtures.rsaRecordingManifest
        let listedHash = self.listedHash, otherHash = self.otherHash

        // The archive is the listed payload: its manifest is kept under that payload hash.
        let matching = store()
        XCTAssertTrue(matching.keepBeforeReprotect(
            archive: archive, payloadHash: listedHash, knownHash: nil,
            hash: { hashed.append($0); return listedHash }, manifest: { _ in rsa }))
        XCTAssertEqual(hashed, [archive])
        XCTAssertEqual(matching.manifest(payloadHash: listedHash), rsa)

        // Another payload (re-protected already): nothing is kept under a hash it wasn't verified against.
        let other = store()
        XCTAssertFalse(other.keepBeforeReprotect(
            archive: archive, payloadHash: listedHash, knownHash: nil,
            hash: { _ in otherHash }, manifest: { _ in rsa }))
        XCTAssertNil(other.manifest(payloadHash: listedHash))

        // A hash the app has of this archive version is used as it is, matching or not, and the archive isn't hashed.
        hashed = []
        let known = store()
        XCTAssertTrue(known.keepBeforeReprotect(
            archive: archive, payloadHash: listedHash, knownHash: listedHash,
            hash: { hashed.append($0); return otherHash }, manifest: { _ in rsa }))
        XCTAssertEqual(known.manifest(payloadHash: listedHash), rsa)
        let knownOther = store()
        XCTAssertFalse(knownOther.keepBeforeReprotect(
            archive: archive, payloadHash: listedHash, knownHash: otherHash,
            hash: { hashed.append($0); return listedHash }, manifest: { _ in rsa }))
        XCTAssertNil(knownOther.manifest(payloadHash: listedHash))
        XCTAssertEqual(hashed, [], "a known hash isn't computed again")
    }

    func testReprotectNeverReplacesAKeptManifestAndAFailureKeepsNothing() throws {
        struct Unreadable: Error {}
        let rsa = CatalogFixtures.rsaRecordingManifest
        let listedHash = self.listedHash

        let kept = store()
        try kept.store(CatalogFixtures.recordingManifest, for: listedHash)
        XCTAssertFalse(kept.keepBeforeReprotect(
            archive: archive, payloadHash: listedHash, knownHash: nil,
            hash: { _ in XCTFail("not hashed"); return listedHash }, manifest: { _ in XCTFail("not read"); return rsa }))
        XCTAssertEqual(kept.manifest(payloadHash: listedHash), CatalogFixtures.recordingManifest, "the kept copy stays")

        let unhashable = store()
        XCTAssertFalse(unhashable.keepBeforeReprotect(
            archive: archive, payloadHash: listedHash, knownHash: nil,
            hash: { _ in throw Unreadable() }, manifest: { _ in rsa }))
        XCTAssertNil(unhashable.manifest(payloadHash: listedHash))

        let unreadable = store()
        XCTAssertFalse(unreadable.keepBeforeReprotect(
            archive: archive, payloadHash: listedHash, knownHash: nil,
            hash: { _ in listedHash }, manifest: { _ in throw Unreadable() }))
        XCTAssertNil(unreadable.manifest(payloadHash: listedHash))

        // A store that can't write: the re-protect goes on, and nothing claims to be kept.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("NotADirectory-\(UUID().uuidString)")
        try Data().write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        XCTAssertFalse(CatalogManifestDirectory(directory: file).keepBeforeReprotect(
            archive: archive, payloadHash: listedHash, knownHash: listedHash,
            hash: { _ in listedHash }, manifest: { _ in rsa }))
    }

    func testEntryConditions() async throws {
        let pq = try await CatalogFixtures.entry("rec-a")
        let rsaMetadata = try await CatalogFixtures.entry("rec-b", legacyRSAMetadata: true)
        XCTAssertEqual(CatalogItemInspector.conditions(of: pq, payloadManifest: nil), [])
        XCTAssertEqual(CatalogItemInspector.conditions(of: pq, payloadManifest: CatalogFixtures.recordingManifest), [])
        XCTAssertEqual(CatalogItemInspector.conditions(of: rsaMetadata, payloadManifest: nil), [.obsoleteCrypto])
        XCTAssertEqual(CatalogItemInspector.conditions(of: pq, payloadManifest: CatalogFixtures.rsaRecordingManifest),
                       [.obsoleteCrypto])
        XCTAssertEqual(CatalogItemInspector.conditions(of: pq, payloadManifest: Data("x".utf8)), [.obsoleteCrypto])
        XCTAssertEqual(CatalogItemInspector.conditions(metadataManifest: nil, payloadManifest: nil),
                       [.obsoleteCrypto]) // unreadable metadata
    }

    func testGateTable() {
        XCTAssertEqual(CatalogPublishGate.decide(.hide, marked: ["a"]), .allowed)
        XCTAssertEqual(CatalogPublishGate.decide(.removeAll, marked: ["a"]), .allowed)
        XCTAssertEqual(CatalogPublishGate.decide(.publish(contentID: "a", archiveIsPostQuantum: true), marked: ["a", "b"]),
                       .allowed)
        XCTAssertEqual(CatalogPublishGate.decide(.publish(contentID: "c", archiveIsPostQuantum: true), marked: ["a", "b"]),
                       .blocked(markedCount: 2))
        XCTAssertEqual(CatalogPublishGate.decide(.publish(contentID: "c", archiveIsPostQuantum: true), marked: []), .allowed)
        XCTAssertEqual(CatalogPublishGate.decide(.publish(contentID: "a", archiveIsPostQuantum: false), marked: ["a"]),
                       .obsoleteArchive)
        XCTAssertEqual(CatalogPublishGate.decide(.publish(contentID: "c", archiveIsPostQuantum: false), marked: []),
                       .obsoleteArchive)
    }

    func testGateCountsAReplacedMarkedEntryAsUpdated() {
        func publish(_ contentID: String, replacing: Set<String>, postQuantum: Bool = true) -> CatalogPublishGate.Change {
            .publish(contentID: contentID, replacing: replacing, archiveIsPostQuantum: postQuantum)
        }
        XCTAssertEqual(CatalogPublishGate.decide(publish("c", replacing: ["a"]), marked: ["a", "b"]), .allowed,
                       "dropping a marked entry for its re-protected archive updates it")
        XCTAssertEqual(CatalogPublishGate.decide(publish("c", replacing: ["x", "b"]), marked: ["a", "b"]), .allowed)
        XCTAssertEqual(CatalogPublishGate.decide(publish("c", replacing: ["x"]), marked: ["a", "b"]),
                       .blocked(markedCount: 2), "replacing an unmarked entry clears nothing")
        XCTAssertEqual(CatalogPublishGate.decide(publish("c", replacing: []), marked: ["a"]), .blocked(markedCount: 1))
        XCTAssertEqual(CatalogPublishGate.decide(publish("c", replacing: ["a"], postQuantum: false), marked: ["a"]),
                       .obsoleteArchive, "an obsolete archive is never published, whatever it replaces")
        XCTAssertEqual(CatalogPublishGate.decide(publish("c", replacing: ["a"]), marked: []), .allowed)
    }

    /// `{"encryptionInformation":{"keyAccess":[{"type":…}]}}`: one key access object per type, in order.
    private static func manifest(keyAccessTypes: [String]) -> Data {
        let manifest: [String: Any] = ["encryptionInformation": ["keyAccess": keyAccessTypes.map { ["type": $0] }]]
        return try! JSONSerialization.data(withJSONObject: manifest)
    }
}

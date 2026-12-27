import ArkavoCatalog
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ArkavoPublishing

/// What a catalog says besides its entries (a profile, and keys this version doesn't know) through every change the
/// service publishes, and the two documents it refuses: one it can't publish over, and one it can't write. The catalog
/// cycle runs against the stub node, a passkey that signs real assertions and a sealer that writes real ZTDFs. No network.
@MainActor
final class CatalogDocumentKeepingTests: XCTestCase {
    private let sub = CatalogFixtures.sub
    /// 2026-10-19T01:02:03Z.
    private nonisolated static let now = Date(timeIntervalSince1970: 1_792_371_723)
    private nonisolated static let validToken = TestTokens.token(sub: TestTokens.sub, exp: 1_792_371_723 + 3600)

    // MARK: - The harness

    private final class Prompts: @unchecked Sendable {
        private let lock = NSLock()
        private var prompts = 0

        var count: Int { lock.withLock { prompts } }
        func note() { lock.withLock { prompts += 1 } }
    }

    private struct Harness {
        let service: CatalogTagService
        let stub: CatalogStub
        let sealer: TestCatalogSealer
        let prompts: Prompts
    }

    /// A service for an account with the fixture campaign, with the fixture manifests kept. `everyone`: the creator chose
    /// everyone on Arkavo and picks free or paid for each recording.
    private func harness(everyone: Bool = false, manifests: CatalogManifestDirectory? = nil) -> Harness {
        let stub = CatalogStub(sub: sub)
        let sealer = TestCatalogSealer()
        let prompts = Prompts()
        let service = Self.makeService(stub: stub, defaults: ThrowawayDefaults.make(for: self), sealer: sealer,
                                       manifests: manifests ?? CatalogFixtures.manifestStore(for: self).seeded(), prompts: prompts,
                                       everyone: everyone)
        return Harness(service: service, stub: stub, sealer: sealer, prompts: prompts)
    }

    /// Built outside the main actor, so the injected closures are not tied to the test's isolation.
    private nonisolated static func makeService(
        stub: CatalogStub, defaults: UserDefaults, sealer: TestCatalogSealer, manifests: CatalogManifestDirectory,
        prompts: Prompts, everyone: Bool
    ) -> CatalogTagService {
        CatalogTagService.test(
            stub: stub,
            assertion: { challenge, allowed in
                prompts.note()
                return try await CatalogFixtures.signingPasskey(challenge, allowed)
            },
            storage: .userDefaults(defaults), tokenProvider: { validToken }, subProvider: { CatalogFixtures.sub },
            everyoneProvider: { _ in everyone }, everyoneAudience: everyone, paidInEveryoneCatalog: everyone,
            sealer: sealer, manifests: manifests, now: { now })
    }

    // MARK: - Documents

    /// A photo as a writer makes one: 8 by 8 pixels, sRGB, with nothing but the picture.
    private func photo() throws -> EmbeddedImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.9, green: 0.4, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return try EmbeddedImage(jpeg: EmbeddedImage.removingMetadata(fromJPEG: jpeg as Data))
    }

    /// The document of `entries` with a profile of `description` and a photo, a top-level key and a profile key this
    /// version doesn't know, and `critical` naming the profile.
    private func document(_ entries: [ArkavoCatalog.CreatorCatalog.Entry],
                          description: String = "Films about bridges.") throws -> Data {
        var catalog = ArkavoCatalog.CreatorCatalog(owner: sub, entries: entries)
        try catalog.setProfile(AccountProfile(description: description, photo: photo()))
        return try document(catalog) { root in
            var profile = try XCTUnwrap(root["profile"] as? [String: Any])
            profile["pronouns"] = "they/them"
            root["profile"] = profile
            root["example"] = [["title": "Bridges", "order": 1], ["title": "Tunnels", "order": 2]] as [[String: Any]]
            root["critical"] = ["profile"]
        }
    }

    /// The document of `catalog` with `change` made to its JSON.
    private func document(_ catalog: ArkavoCatalog.CreatorCatalog,
                          _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: catalog.encoded()) as? [String: Any])
        try change(&root)
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// A document a newer app wrote: it lists `rec-a`, and `critical` names a key this version doesn't know.
    private func newerDocument() async throws -> Data {
        try document(ArkavoCatalog.CreatorCatalog(owner: sub, entries: [try await CatalogFixtures.entry("rec-a")])) {
            $0["exampleOfANewerApp"] = ["rec-a": ["one", "two"]]
            $0["critical"] = ["exampleOfANewerApp"]
        }
    }

    /// Everything a document says but its entries.
    private func besidesEntries(_ document: Data) throws -> NSDictionary {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: document) as? [String: Any])
        root["entries"] = nil
        return root as NSDictionary
    }

    /// The document the stored pointer's envelope holds.
    private func stored(_ h: Harness) async throws -> Data {
        let envelope = await h.stub.currentEnvelope
        return try await CatalogTestKAS.plaintext(of: try XCTUnwrap(envelope))
    }

    @discardableResult
    private func seed(_ h: Harness, seq: UInt64 = 2, _ document: Data,
                      attribute: String = CatalogFixtures.campaignFQN) async throws -> Data {
        let envelope = try await CatalogFixtures.envelope(document: document, attribute: attribute)
        await h.stub.setPointer(seq: seq, envelope: envelope)
        return envelope
    }

    private func publication(_ contentID: String, hash: String = CatalogFixtures.hashA,
                             manifest: Data = CatalogFixtures.recordingManifest,
                             replacing: [String] = []) -> CatalogPublication {
        CatalogFixtures.publication(contentID, hash: hash, manifest: manifest, replacing: replacing)
    }

    private func title(_ raw: String) throws -> RecordingTitle { try XCTUnwrap(RecordingTitle(raw)) }

    private func puts(_ h: Harness) async -> Int { await h.stub.requests.filter { $0.method == "PUT" }.count }

    /// The stored document lists `contentIDs` and says everything else `original` says, value for value.
    private func assertKept(_ h: Harness, _ original: Data, listing contentIDs: [String], puts expectedPuts: Int,
                            _ context: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let sent = await puts(h)
        XCTAssertEqual(sent, expectedPuts, context, file: file, line: line)
        let now = try await stored(h)
        XCTAssertEqual(try besidesEntries(now), try besidesEntries(original), context, file: file, line: line)
        let catalog = try ArkavoCatalog.CreatorCatalog.decode(now, owner: sub)
        XCTAssertEqual(catalog.entries.map(\.contentID), contentIDs, context, file: file, line: line)
        // The document is written as `CreatorCatalog` writes it, so nothing of it changes on the way either.
        XCTAssertEqual(try catalog.encoded(), now, context, file: file, line: line)
    }

    private func expect(_ expected: CatalogTagError, _ context: String = "", file: StaticString = #filePath,
                        line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(context): expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CatalogTagError, expected, "\(context): \(error)", file: file, line: line)
        }
    }

    // MARK: - What a change keeps

    func testEveryPublishRenameAndRemovalKeepsWhatTheCatalogSaysBesidesItsEntries() async throws {
        let h = harness()
        let original = try document([try await CatalogFixtures.entry("rec-a")])
        // What the test compares is really there, and readable.
        let read = try ArkavoCatalog.CreatorCatalog.decode(original, owner: sub)
        XCTAssertEqual(read.profile.value?.description, "Films about bridges.")
        XCTAssertNotNil(read.profile.value?.photo.image, "a photo the catalog accepts")
        XCTAssertEqual(read.unknownKeys, ["example"])
        XCTAssertEqual(read.issues, [])
        XCTAssertEqual(try besidesEntries(original).allKeys.compactMap { $0 as? String }.sorted(),
                       ["critical", "example", "owner", "profile", "schema"])
        try await seed(h, original)

        try await h.service.upsert(publication("rec-b", hash: CatalogFixtures.hashB))
        try await assertKept(h, original, listing: ["rec-a", "rec-b"], puts: 1, "a recording is listed")

        try await h.service.upsert(publication("rec-a", hash: CatalogFixtures.hashC))
        try await assertKept(h, original, listing: ["rec-a", "rec-b"], puts: 2, "a listed one gets another payload")

        try await h.service.upsert(publication("rec-c", replacing: ["rec-a"]))
        try await assertKept(h, original, listing: ["rec-b", "rec-c"], puts: 3, "an entry is replaced")

        try await h.service.remove(contentID: "rec-c")
        try await assertKept(h, original, listing: ["rec-b"], puts: 4, "one is removed")

        try await h.service.remove(contentID: "rec-b")
        try await assertKept(h, original, listing: [], puts: 5, "the last one is removed")

        try await h.service.upsert(publication("rec-d"))
        try await assertKept(h, original, listing: ["rec-d"], puts: 6, "an emptied catalog lists one again")

        try await h.service.rename(contentID: "rec-d", title: title("Bridges at night"))
        try await assertKept(h, original, listing: ["rec-d"], puts: 7, "one gets another title")
        let renamed = try await h.stub.currentCatalog()?.entries.first
        let metadata = try await CatalogFixtures.metadata(of: XCTUnwrap(renamed))
        XCTAssertEqual(metadata.title, "Bridges at night")
    }

    func testARerunKeepsWhatTheOtherDeviceSaved() async throws {
        let h = harness()
        try await seed(h, try document([try await CatalogFixtures.entry("rec-a")]))
        // Another device saves another profile first, and the node answers 409.
        let winner = try document([try await CatalogFixtures.entry("rec-a"), try await CatalogFixtures.entry("rec-x")],
                                  description: "Films about tunnels.")
        await h.stub.raceNextV2Put(seq: 4, envelope: try await CatalogFixtures.envelope(document: winner))
        try await h.service.upsert(publication("rec-b", hash: CatalogFixtures.hashB))
        try await assertKept(h, winner, listing: ["rec-a", "rec-b", "rec-x"], puts: 2, "a conflict")

        // The same between a publish's prepare and its commit.
        let prepared = try await h.service.prepare(.list(publication("rec-c", hash: CatalogFixtures.hashC)), beforeSigning: { _ in })
        let later = try document([try await CatalogFixtures.entry("rec-y")], description: "Films about ferries.")
        try await seed(h, seq: 9, later)
        try await h.service.commit(prepared)
        try await assertKept(h, later, listing: ["rec-c", "rec-y"], puts: 3, "a base that moved")

        // A rename that meets another device's profile keeps that one too.
        let last = try document([try await CatalogFixtures.entry("rec-a")], description: "Films about locks.")
        await h.stub.raceNextV2Put(seq: 20, envelope: try await CatalogFixtures.envelope(document: last))
        try await seed(h, seq: 15, try document([try await CatalogFixtures.entry("rec-a")]))
        try await h.service.rename(contentID: "rec-a", title: title("New"))
        try await assertKept(h, last, listing: ["rec-a"], puts: 5, "a rename's conflict")
    }

    func testOpeningTheCatalogToEveryoneKeepsIt() async throws {
        // The one update that changes no entry: the same payload again, once nothing holds the opening back.
        let official = CatalogEnvelope.officialAttribute(subject: sub)
        let manifest = CatalogFixtures.recordingManifest(attributes: [official, CatalogFixtures.campaignFQN])
        let h = harness(everyone: true)
        let original = try document([try await CatalogFixtures.entry(
            "rec-a", manifest: manifest, attributeFQNs: [official, CatalogFixtures.campaignFQN])])
        try await seed(h, original)
        try await h.service.upsert(publication("rec-a", manifest: manifest))
        let envelope = await h.stub.currentEnvelope
        XCTAssertEqual(CatalogTagService.envelopeAttribute(of: envelope, owner: sub), official)
        try await assertKept(h, original, listing: ["rec-a"], puts: 1, "the catalog opens to everyone")
    }

    /// A rename keeps a catalog that is open to everyone as it is, and is held to the same setting as a listing under it; a
    /// removal isn't.
    func testARenameOfACatalogOpenToEveryoneIsHeldAsAListingIs() async throws {
        let official = CatalogEnvelope.officialAttribute(subject: sub)
        let manifest = CatalogFixtures.recordingManifest(attributes: [official, CatalogFixtures.campaignFQN])
        for everyone in [true, false] {
            let manifests = CatalogFixtures.manifestStore(for: self)
            try manifests.store(manifest, for: CatalogFixtures.hashA)
            let h = harness(everyone: everyone, manifests: manifests)
            let original = try document([try await CatalogFixtures.entry(
                "rec-a", manifest: manifest, attributeFQNs: [official, CatalogFixtures.campaignFQN])])
            try await seed(h, original, attribute: official)
            let new = try title("New")
            if everyone {
                try await h.service.rename(contentID: "rec-a", title: new)
                let envelope = await h.stub.currentEnvelope
                XCTAssertEqual(CatalogTagService.envelopeAttribute(of: envelope, owner: sub), official)
                try await assertKept(h, original, listing: ["rec-a"], puts: 1, "a rename")
            } else {
                await expect(.unsealable) { try await h.service.rename(contentID: "rec-a", title: new) }
                XCTAssertEqual(h.prompts.count, 0)
                try await h.service.remove(contentID: "rec-a")
                try await assertKept(h, original, listing: [], puts: 1, "a removal")
            }
        }
    }

    func testAProfileOnlyANewerAppReadsIsKeptWhole() async throws {
        // The profile's own `critical` never refuses the catalog: the profile is not readable, and stays.
        let h = harness()
        let original = try document(
            ArkavoCatalog.CreatorCatalog(owner: sub, entries: [try await CatalogFixtures.entry("rec-a")])) {
            $0["profile"] = ["description": "Films about bridges.", "example": "Span it.", "critical": ["example"]] as [String: Any]
        }
        guard case .unsupported = try ArkavoCatalog.CreatorCatalog.decode(original).profile else {
            return XCTFail("the fixture's profile is meant to be unreadable")
        }
        try await seed(h, original)
        try await h.service.upsert(publication("rec-b", hash: CatalogFixtures.hashB))
        try await assertKept(h, original, listing: ["rec-a", "rec-b"], puts: 1, "publish")
        try await h.service.rename(contentID: "rec-b", title: title("New"))
        try await assertKept(h, original, listing: ["rec-a", "rec-b"], puts: 2, "rename")
        try await h.service.remove(contentID: "rec-a")
        try await assertKept(h, original, listing: ["rec-b"], puts: 3, "removal")
    }

    func testRemovingEverythingStartsAfresh() async throws {
        let listed = harness()
        try await seed(listed, try document([try await CatalogFixtures.entry("rec-a")]))
        let cleared = try await listed.service.removeAll()
        XCTAssertTrue(cleared)
        let empty = try ArkavoCatalog.CreatorCatalog(owner: sub).encoded()
        let after = try await stored(listed)
        XCTAssertEqual(after, empty, "no entry, no profile, no other key")

        // A catalog that lists nothing but still has a profile is cleared too; an empty one asks for no prompt.
        let unlisted = harness()
        try await seed(unlisted, try document([]))
        let clearedProfile = try await unlisted.service.removeAll()
        XCTAssertTrue(clearedProfile)
        let afterProfile = try await stored(unlisted)
        XCTAssertEqual(afterProfile, empty)
        XCTAssertEqual(unlisted.prompts.count, 1)
        let again = try await unlisted.service.removeAll()
        XCTAssertFalse(again)
        XCTAssertEqual(unlisted.prompts.count, 1)
        let sent = await puts(unlisted)
        XCTAssertEqual(sent, 1)
    }

    // MARK: - A catalog that needs a newer app

    func testACatalogThatNeedsANewerAppIsNeverPublishedOver() async throws {
        let h = harness()
        let envelope = try await seed(h, try await newerDocument())
        await expect(.catalogNeedsNewerApp, "publish") { try await h.service.upsert(publication("rec-b")) }
        await expect(.catalogNeedsNewerApp, "prepare") {
            _ = try await h.service.prepare(.list(publication("rec-b")), beforeSigning: { _ in })
        }
        let new = try title("New")
        await expect(.catalogNeedsNewerApp, "rename") { try await h.service.rename(contentID: "rec-a", title: new) }
        await expect(.catalogNeedsNewerApp, "removal") { try await h.service.remove(contentID: "rec-a") }
        await expect(.catalogNeedsNewerApp, "removing everything") { _ = try await h.service.removeAll() }
        await expect(.catalogNeedsNewerApp, "the live read") { _ = try await h.service.readLiveCatalog() }

        XCTAssertTrue(h.sealer.seals.isEmpty, "nothing sealed")
        XCTAssertEqual(h.prompts.count, 0, "nothing signed")
        let sent = await puts(h)
        XCTAssertEqual(sent, 0, "nothing sent")
        let current = await h.stub.currentEnvelope
        XCTAssertEqual(current, envelope, "the catalog is as it was")
    }

    func testACommitStopsWhenANewerAppSavedTheCatalogMeanwhile() async throws {
        let h = harness()
        try await seed(h, try document([try await CatalogFixtures.entry("rec-a")]))
        let prepared = try await h.service.prepare(.list(publication("rec-b", hash: CatalogFixtures.hashB)), beforeSigning: { _ in })
        let newer = try await seed(h, seq: 7, try await newerDocument())
        await expect(.catalogNeedsNewerApp, "commit") { try await h.service.commit(prepared) }
        let sent = await puts(h)
        XCTAssertEqual(sent, 0)
        let current = await h.stub.currentEnvelope
        XCTAssertEqual(current, newer)
    }

    func testACatalogThatNeedsANewerAppHasItsOwnError() {
        XCTAssertEqual(IrohPublishError(catalogError: CatalogTagError.catalogNeedsNewerApp), .catalogNeedsNewerApp)
    }

    // MARK: - A catalog with no room left

    func testACatalogTooLargeToWriteIsRefusedUntilARecordingIsRemoved() async throws {
        let h = harness()
        // One entry, and a key that leaves less room than another entry takes.
        let base = ArkavoCatalog.CreatorCatalog(owner: sub, entries: [try await CatalogFixtures.entry("rec-a")])
        let room = ArkavoCatalog.CreatorCatalog.maxEncodedBytes - base.encodedSize - #""example":"","#.utf8.count
        let original = try document(base) { $0["example"] = String(repeating: "x", count: room - 1_000) }
        XCTAssertEqual(original.count, ArkavoCatalog.CreatorCatalog.maxEncodedBytes - 1_000)
        try await seed(h, original)

        await expect(.catalogTooLarge) { try await h.service.upsert(publication("rec-b", hash: CatalogFixtures.hashB)) }
        XCTAssertTrue(h.sealer.envelopeSeals.isEmpty, "no envelope is sealed")
        XCTAssertEqual(h.prompts.count, 0)
        let sent = await puts(h)
        XCTAssertEqual(sent, 0)

        // Removing one makes the room, and keeps the rest.
        try await h.service.remove(contentID: "rec-a")
        try await assertKept(h, original, listing: [], puts: 1, "removal")
        try await h.service.upsert(publication("rec-b", hash: CatalogFixtures.hashB))
        try await assertKept(h, original, listing: ["rec-b"], puts: 2, "publish")
    }

    func testATitleTheCatalogHasNoRoomForIsRefused() async throws {
        // The entry as a rename writes it, and a key that leaves room for a title as long as its own but not for the
        // longest one.
        let h = harness()
        try await seed(h, try document(ArkavoCatalog.CreatorCatalog(
            owner: sub, entries: [try await CatalogFixtures.entry("rec-a")])) { _ in })
        try await h.service.rename(contentID: "rec-a", title: title("Bridge"))
        let base = try ArkavoCatalog.CreatorCatalog.decode(try await stored(h), owner: sub)
        let room = ArkavoCatalog.CreatorCatalog.maxEncodedBytes - base.encodedSize - #""example":"","#.utf8.count
        let original = try document(base) { $0["example"] = String(repeating: "x", count: room - 200) }
        let envelope = try await seed(h, seq: 5, original)
        let (seals, prompts, sent) = (h.sealer.envelopeSeals.count, h.prompts.count, await puts(h))

        let long = try title(String(repeating: "橋", count: 170))
        XCTAssertEqual(long.text.utf8.count, 510)
        await expect(.catalogTooLarge) { try await h.service.rename(contentID: "rec-a", title: long) }
        XCTAssertEqual(h.sealer.envelopeSeals.count, seals, "no envelope is sealed")
        XCTAssertEqual(h.prompts.count, prompts, "nothing signed")
        let after = await puts(h)
        XCTAssertEqual(after, sent, "nothing sent")
        let current = await h.stub.currentEnvelope
        XCTAssertEqual(current, envelope, "the catalog is as it was")

        // One that fits is taken.
        try await h.service.rename(contentID: "rec-a", title: title("Tunnel"))
        try await assertKept(h, original, listing: ["rec-a"], puts: sent + 1, "a title that fits")
    }

    func testEachReasonADocumentCannotBeWrittenHasItsError() {
        let size = CatalogTagService.refusal(toWrite: .tooLarge)
        XCTAssertEqual(size, .catalogTooLarge)
        XCTAssertEqual(IrohPublishError(catalogError: size), .catalogTooLarge)
        let count = CatalogTagService.refusal(toWrite: .tooManyEntries)
        XCTAssertEqual(count, .catalogFull)
        XCTAssertEqual(IrohPublishError(catalogError: count), .catalogFull)
        XCTAssertEqual(CatalogTagService.refusal(toWrite: .unsupportedProfile), .unsupportedProfile)
        XCTAssertEqual(CatalogTagService.refusal(toWrite: .profile(.description(.tooLong))),
                       .invalidProfile(.description(.tooLong)))
        // No change the service makes leads to these, so they map as the catalog's checks do.
        for error in [CreatorCatalogError.profileTooDeep, .critical, .malformed, .metadata(0)] {
            let refusal = CatalogTagService.refusal(toWrite: error)
            XCTAssertEqual(refusal, .unsealable, "\(error)")
            XCTAssertEqual(IrohPublishError(catalogError: refusal), .catalogChecksFailed, "\(error)")
        }
    }
}

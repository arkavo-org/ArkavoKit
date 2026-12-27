import Foundation
import Synchronization
import XCTest
@testable import ArkavoPublishing

/// A storage of an app's own: bytes by key, and nothing else.
final class MemoryStorage: PublishingStorage {
    private let values = Mutex<[String: Data]>([:])

    var keys: Set<String> { values.withLock { Set($0.keys) } }

    func value(forKey key: String) -> Data? { values.withLock { $0[key] } }
    func setValue(_ value: Data?, forKey key: String) { values.withLock { $0[key] = value } }
}

/// The stores keep what they keep in `UserDefaults` under the layout it has always had there, and need no more of
/// another storage than bytes by key.
final class PublishingStorageTests: XCTestCase {
    private let sub = TestTokens.sub
    private let sha = String(repeating: "a", count: 64)
    /// A `Date` with a fraction of a second no text format would keep.
    private let instant = Date(timeIntervalSinceReferenceDate: 814_064_523.123456789)

    func testUserDefaultsKeepsEachValueAsTheObjectItIs() throws {
        let defaults = ThrowawayDefaults.make(for: self)
        let storage = UserDefaultsStorage(defaults)
        let objects: [String: NSObject] = [
            "date": instant as NSDate, "integer": NSNumber(value: UInt64(9_007_199_254_740_991)), "text": "text" as NSString,
            "table": ["a": ["b": "c"]] as NSDictionary, "flags": ["on": true, "off": false] as NSDictionary,
        ]
        for (key, object) in objects {
            storage.setObject(object, forKey: key)
            XCTAssertEqual(defaults.object(forKey: key) as? NSObject, object, key)
            XCTAssertEqual(storage.object(forKey: key) as? NSObject, object, key)
            storage.setObject(nil, forKey: key)
            XCTAssertNil(defaults.object(forKey: key), key)
            XCTAssertNil(storage.value(forKey: key), key)
        }
        storage.setValue(Data("not a property list".utf8), forKey: "text")
        XCTAssertNil(storage.value(forKey: "text"))
    }

    /// What an app stored before, written here with `UserDefaults` alone.
    func testTheStoresReadAnExistingLayout() async {
        let defaults = ThrowawayDefaults.make(for: self)
        defaults.set([sub: NSNumber(value: 7)], forKey: TestKeys.seq)
        defaults.set([sub: true, "other": false], forKey: TestKeys.everyone)
        defaults.set([sub: ["rec-a": sha]], forKey: TestKeys.published)
        defaults.set([sub: ["rec-a": "file-a"]], forKey: TestKeys.links)

        let storage = UserDefaultsStorage(defaults)
        XCTAssertEqual(CatalogSeqStore(storage: storage, key: TestKeys.seq, confirmedKey: TestKeys.confirmed).highest(sub: sub), 7)
        let choice = CatalogAudienceChoice(storage: storage, key: TestKeys.everyone,
                                           permission: EveryoneAudiencePermission { _ in .noAnswer }, remembersTurnedOff: true)
        XCTAssertTrue(choice.isChosen(sub: sub))
        XCTAssertTrue(choice.isTurnedOff(sub: "other"))
        let published = PublishedContentStore(storage: storage, key: TestKeys.published, linksKey: TestKeys.links,
                                              archivesKey: TestKeys.archives)
        XCTAssertEqual(published.contentIDs(sub: sub), ["rec-a"])
        XCTAssertEqual(published.links(sub: sub), ["rec-a": "file-a"])
    }

    func testTheStoresWorkOverBytesAlone() {
        let storage = MemoryStorage()
        let seqs = CatalogSeqStore(storage: storage, key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        seqs.record(sub: sub, seq: 3)
        XCTAssertEqual(seqs.highest(sub: sub), 3)
        let choice = CatalogAudienceChoice(storage: storage, key: TestKeys.everyone,
                                           permission: EveryoneAudiencePermission { _ in .noAnswer }, remembersTurnedOff: true)
        choice.setChosen(true, sub: sub)
        choice.setChosen(false, sub: "other")
        XCTAssertTrue(choice.isChosen(sub: sub))
        XCTAssertTrue(choice.isTurnedOff(sub: "other"))
        let published = PublishedContentStore(storage: storage, key: TestKeys.published, linksKey: TestKeys.links,
                                              archivesKey: TestKeys.archives)
        published.record(sub: sub, contentID: "rec-a", payloadHash: sha, fileKey: "file-a")
        XCTAssertTrue(published.isPublished(sub: sub, contentID: "rec-a"))
        XCTAssertEqual(published.links(sub: sub), ["rec-a": "file-a"])

        CatalogAudienceChoice.forget(sub: sub, in: storage, key: TestKeys.everyone)
        XCTAssertFalse(choice.isChosen(sub: sub))
        CatalogAudienceChoice.forget(sub: "other", in: storage, key: TestKeys.everyone)
        XCTAssertEqual(storage.keys, [TestKeys.seq, TestKeys.published, TestKeys.links, TestKeys.archives])
    }
}

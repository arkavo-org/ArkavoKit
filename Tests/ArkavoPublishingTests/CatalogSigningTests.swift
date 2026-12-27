import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// The pointer as it is signed (ArkavoCatalog's `CatalogPointer`, `Base64URL` and `CatalogBundle`), and the store of the
/// highest sequence number each account signed.
final class CatalogSigningTests: XCTestCase {
    static let owner = "0b2c3d4e-0000-4000-8000-000000000002"
    static let exampleHash = String(repeating: "4f", count: 32)
    static let exampleIndexHash = String(repeating: "ab", count: 32)
    static let issuedAt = Date(timeIntervalSince1970: 1_792_371_723)
    static let exampleJSON = #"{"schema":"arkavo.catalog-pointer/2","owner":"0b2c3d4e-0000-4000-8000-000000000002","seq":7,"catalogHash":"\#(exampleHash)","catalogSize":1234,"indexHash":"\#(exampleIndexHash)","issuedAt":"2026-10-19T01:02:03Z"}"#

    private func pointer(owner: String = owner, seq: UInt64 = 7, size: Int = 1234, issuedAt: Date = issuedAt,
                         hash: String = exampleHash, indexHash: String = exampleIndexHash) -> CatalogPointer? {
        try? CatalogPointer(owner: owner, seq: seq, catalogHash: hash, catalogSize: size,
                            indexHash: indexHash, issuedAt: issuedAt)
    }

    private func suite(_ name: String = #function) -> UserDefaults {
        ThrowawayDefaults.make(for: self)
    }

    func testBase64URLIsUnpaddedAndURLSafe() {
        XCTAssertEqual(Base64URL.encode(Data([0xfb, 0xff])), "-_8")
        XCTAssertEqual(Base64URL.encode(Data(0..<16)), "AAECAwQFBgcICQoLDA0ODw")
        XCTAssertEqual(Base64URL.decode("-_8"), Data([0xfb, 0xff]))
        XCTAssertEqual(Base64URL.decode("AAECAwQFBgcICQoLDA0ODw"), Data(0..<16))
        XCTAssertEqual(Base64URL.decode("AA"), Data([0]))
        for refused in ["AAECAwQFBgcICQoLDA0ODw==", "+/8", "AB", "A A"] {
            XCTAssertNil(Base64URL.decode(refused), "\(refused)")
        }
    }

    func testPointerBytesAreExactlyTheSignedJSON() throws {
        let pointer = try XCTUnwrap(pointer())
        XCTAssertEqual(String(decoding: pointer.bytes, as: UTF8.self), Self.exampleJSON)
        XCTAssertEqual(pointer.owner, Self.owner)
        XCTAssertEqual(pointer.seq, 7)
        XCTAssertEqual(pointer.catalogHash, Self.exampleHash)
        XCTAssertEqual(pointer.catalogSize, 1234)
        XCTAssertEqual(pointer.indexHash, Self.exampleIndexHash)
        XCTAssertEqual(pointer.issuedAt, Self.issuedAt)
        let fractional = try XCTUnwrap(self.pointer(issuedAt: Date(timeIntervalSince1970: 1_792_371_723.9)))
        XCTAssertEqual(fractional.bytes, pointer.bytes, "issuedAt is whole seconds")
    }

    func testPointerRefusesValuesOutsideTheContract() {
        XCTAssertNotNil(pointer(seq: 1))
        XCTAssertNotNil(pointer(seq: CatalogPointer.maxSeq))
        XCTAssertEqual(CatalogPointer.maxSeq, 9_007_199_254_740_991)
        // The envelope's byte length, 1 to 4194304 (`CatalogEnvelope.maxBytes`).
        XCTAssertEqual(CatalogEnvelope.maxBytes, 4_194_304)
        XCTAssertNotNil(pointer(size: 4_194_304))
        XCTAssertNil(pointer(seq: 0))
        XCTAssertNil(pointer(seq: CatalogPointer.maxSeq + 1))
        XCTAssertNil(pointer(size: 0))
        XCTAssertNil(pointer(size: 4_194_305))
        for owner in ["", ".", "a..b", "has space"] {
            XCTAssertNil(pointer(owner: owner), "\(owner)")
        }
        XCTAssertNil(pointer(hash: String(repeating: "4F", count: 32)))
        XCTAssertNil(pointer(hash: "4f"))
        XCTAssertNil(pointer(indexHash: String(repeating: "AB", count: 32)))
        XCTAssertNil(pointer(indexHash: "ab"))
    }

    func testDecodeReadsAStoredPointerStrictly() throws {
        let stored = try CatalogPointer.decode(Data(Self.exampleJSON.utf8))
        XCTAssertEqual(stored, pointer())

        func decode(_ json: String) -> CatalogPointer? { try? CatalogPointer.decode(Data(json.utf8)) }
        func variant(_ from: String, _ to: String) -> String {
            Self.exampleJSON.replacingOccurrences(of: from, with: to)
        }
        XCTAssertNil(decode(variant(#","catalogSize":1234"#, #","catalogSize":1234,"extra":1"#)))
        XCTAssertNil(decode(variant(#","catalogSize":1234"#, "")))
        // /2 without indexHash, /1 with indexHash, and unknown schema are refused; a stored 6-key /1 decodes.
        let indexHashMember = #","indexHash":"\#(Self.exampleIndexHash)""#
        XCTAssertNil(decode(variant(indexHashMember, "")))
        XCTAssertNil(decode(variant("catalog-pointer/2", "catalog-pointer/1")))
        XCTAssertNil(decode(variant("catalog-pointer/2", "catalog-pointer/1")
            .replacingOccurrences(of: #""\#(Self.exampleIndexHash)""#, with: "null")))
        let storedV1 = try CatalogPointer.decode(Data(variant("catalog-pointer/2", "catalog-pointer/1")
            .replacingOccurrences(of: indexHashMember, with: "").utf8))
        XCTAssertNil(storedV1.indexHash)
        XCTAssertEqual(storedV1.seq, 7)
        XCTAssertNil(decode(variant("catalog-pointer/2", "catalog-pointer/3")))
        XCTAssertNil(decode(variant(#""seq":7"#, #""seq":"7""#)))
        XCTAssertNil(decode(variant(#""seq":7"#, #""seq":7.5"#)))
        XCTAssertNil(decode(variant(#""seq":7"#, #""seq":true"#)))
        XCTAssertNil(decode(variant(#""seq":7"#, #""seq":7.0"#)))
        XCTAssertNil(decode(variant(#""seq":7"#, #""seq":18446744073709551615"#)))
        XCTAssertNil(decode(variant(#""seq":7"#, #""seq":0"#)))
        XCTAssertNil(decode(variant(#""catalogSize":1234"#, #""catalogSize":0"#)))
        XCTAssertNil(decode(variant("2026-10-19T01:02:03Z", "2026-10-19 01:02:03Z")))
        XCTAssertNil(decode(variant(Self.exampleHash, Self.exampleHash.uppercased())))
        XCTAssertNil(decode("[]"))
        XCTAssertNil(decode("not json"))
        XCTAssertNil(decode(Self.exampleJSON + String(repeating: " ", count: CatalogPointer.maxBytes)))
    }

    func testNextSeqIsOneMoreThanTheHigherOfStoredAndLocal() {
        XCTAssertEqual(CatalogPointer.nextSeq(stored: nil, localHighest: nil), 1)
        XCTAssertEqual(CatalogPointer.nextSeq(stored: 7, localHighest: nil), 8)
        XCTAssertEqual(CatalogPointer.nextSeq(stored: nil, localHighest: 9), 10)
        XCTAssertEqual(CatalogPointer.nextSeq(stored: 7, localHighest: 9), 10)
        XCTAssertEqual(CatalogPointer.nextSeq(stored: 9, localHighest: 7), 10)
        XCTAssertNil(CatalogPointer.nextSeq(stored: CatalogPointer.maxSeq, localHighest: nil))
        XCTAssertNil(CatalogPointer.nextSeq(stored: nil, localHighest: UInt64.max))
    }

    func testSeqStoreKeepsTheHighestPerAccount() {
        let defaults = suite()
        let store = CatalogSeqStore(storage: .userDefaults(defaults), key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        XCTAssertNil(store.highest(sub: "A"))
        store.record(sub: "A", seq: 5)
        store.record(sub: "A", seq: 3)
        XCTAssertEqual(store.highest(sub: "A"), 5)
        store.record(sub: "B", seq: 9)
        XCTAssertEqual(store.highest(sub: "A"), 5)
        XCTAssertEqual(store.highest(sub: "B"), 9)
        store.record(sub: "A", seq: 6)
        XCTAssertEqual(store.highest(sub: "A"), 6)

        let raw = defaults.dictionary(forKey: TestKeys.seq) as? [String: Int64]
        XCTAssertEqual(raw, ["A": 6, "B": 9])
    }

    func testSeqStoreReadsStoredInt64s() {
        let defaults = suite()
        defaults.set(["A": NSNumber(value: Int64(12))], forKey: TestKeys.seq)
        let store = CatalogSeqStore(storage: .userDefaults(defaults), key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        XCTAssertEqual(store.highest(sub: "A"), 12)
        XCTAssertEqual(CatalogPointer.nextSeq(stored: nil, localHighest: store.highest(sub: "A")), 13)
    }

    func testSeqStoreIgnoresValuesThatAreNotNumbers() {
        let defaults = suite()
        let store = CatalogSeqStore(storage: .userDefaults(defaults), key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        defaults.set("garbage", forKey: TestKeys.seq)
        XCTAssertNil(store.highest(sub: "A"))
        store.record(sub: "A", seq: 2)
        XCTAssertEqual(store.highest(sub: "A"), 2)

        defaults.set(["A": "9", "B": true, "C": 4, "D": 4.5], forKey: TestKeys.seq)
        XCTAssertNil(store.highest(sub: "A"))
        XCTAssertNil(store.highest(sub: "B"))
        XCTAssertEqual(store.highest(sub: "C"), 4)
        XCTAssertNil(store.highest(sub: "D"))
        store.record(sub: "A", seq: 1)
        XCTAssertEqual(store.highest(sub: "A"), 1)
        XCTAssertEqual(store.highest(sub: "C"), 4)
    }

    func testSeqStoreIgnoresValuesOutsideTheSeqRange() {
        let defaults = suite()
        let store = CatalogSeqStore(storage: .userDefaults(defaults), key: TestKeys.seq, confirmedKey: TestKeys.confirmed)
        defaults.set([
            "A": NSNumber(value: Int64.max), "B": 0, "C": -3, "D": NSNumber(value: CatalogPointer.maxSeq + 1),
            "E": NSNumber(value: CatalogPointer.maxSeq), "F": NSNumber(value: UInt64.max),
        ], forKey: TestKeys.seq)
        for sub in ["A", "B", "C", "D", "F"] { XCTAssertNil(store.highest(sub: sub), sub) }
        XCTAssertEqual(store.highest(sub: "E"), CatalogPointer.maxSeq)
        XCTAssertEqual(CatalogPointer.nextSeq(stored: nil, localHighest: store.highest(sub: "A")), 1)
        store.record(sub: "A", seq: 4)
        XCTAssertEqual(store.highest(sub: "A"), 4)
    }

    func testBundleEncodesExactlyTheContractKeys() throws {
        let bundle = try CatalogBundle(
            pointer: Data("p".utf8), credentialID: Data("i".utf8), authenticatorData: Data("a".utf8),
            clientDataJSON: Data("c".utf8), signature: Data("s".utf8), attestation: Data("k".utf8))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: bundle.encoded()) as? [String: Any])
        XCTAssertEqual(root.keys.sorted(), ["assertion", "credential", "pointer"])
        let assertion = try XCTUnwrap(root["assertion"] as? [String: Any])
        XCTAssertEqual(assertion.keys.sorted(), ["authenticatorData", "clientDataJSON", "credentialId", "signature"])
        XCTAssertEqual(root["pointer"] as? String, Base64URL.encode(Data("p".utf8)))
        XCTAssertEqual(try CatalogBundle.decode(bundle.encoded()), bundle)
    }
}

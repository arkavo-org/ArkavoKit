import CryptoKit
import Foundation
import Testing
@testable import ArkavoCatalog

/// identity.arkavo.net's COSE_KeySet: the parser keeps every usable EC2 P-256 and AKP ML-DSA-87 entry by kid, with its
/// algorithm.
struct IdentityKeySetParserTests {
    private typealias Fixture = CatalogV2Fixture

    @Test
    func theEntryBuilderReproducesTheGoldenSet() {
        #expect(TestCBOR.array([Fixture.keySetEntry()]).data == Fixture.goldenKeySet)
    }

    @Test
    func parsesTheGoldenKidSet() throws {
        let keys = try #require(IdentityKeySetParser.parse(Fixture.goldenKeySet))
        #expect(keys.count == 1)
        #expect(try #require(keys[Fixture.goldenKID]?.es256).x963Representation == Fixture.idpPublicKeyX963)
    }

    @Test
    func parsesTheLiveSet() throws {
        let keys = try #require(IdentityKeySetParser.parse(Fixture.liveKeySet))
        #expect(keys.count == 1)
        #expect(try #require(keys[Fixture.liveKID]?.es256).x963Representation == Fixture.livePublicKeyX963)
    }

    /// A retired key the set still lists is kept beside the current one.
    @Test
    func parsesASetOfTwoKids() throws {
        let keys = try #require(IdentityKeySetParser.parse(Fixture.goldenAndLiveKeySet))
        #expect(keys.count == 2)
        #expect(try #require(keys[Fixture.goldenKID]?.es256).x963Representation == Fixture.idpPublicKeyX963)
        #expect(try #require(keys[Fixture.liveKID]?.es256).x963Representation == Fixture.livePublicKeyX963)
    }

    // MARK: ML-DSA-87 (AKP) entries

    @Test
    func parsesAnAKPEntry() throws {
        let keys = try #require(IdentityKeySetParser.parse(TestCBOR.array([Fixture.akpKeySetEntry()]).data))
        #expect(keys.count == 1)
        let key = try #require(keys[Fixture.mlDSAKID])
        #expect(key.algorithm == .mlDSA87)
        #expect(key.mlDSA87 == Fixture.mlDSAPublicKey)
        #expect(key.es256 == nil)
    }

    /// The rollout's set lists the ES256 key and the ML-DSA-87 key, each under its own kid and with its own algorithm.
    @Test
    func parsesAMixedSet() throws {
        let keys = try #require(IdentityKeySetParser.parse(Fixture.mixedKeySet))
        #expect(keys.count == 2)
        let es256 = try #require(keys[Fixture.goldenKID])
        #expect(es256.algorithm == .es256)
        #expect(es256.es256?.x963Representation == Fixture.idpPublicKeyX963)
        let mlDSA = try #require(keys[Fixture.mlDSAKID])
        #expect(mlDSA.algorithm == .mlDSA87)
        #expect(mlDSA.mlDSA87 == Fixture.mlDSAPublicKey)
    }

    /// The parser sets no size limit, so a set of six ML-DSA-87 keys, the most a 16,384-byte fetch holds, parses.
    @Test
    func parsesASetOfSixMLDSA87Keys() throws {
        let entries = try (0..<6).map { index -> TestCBOR in
            let pub = try MLDSA87.PrivateKey(seedRepresentation: Data(repeating: UInt8(index), count: 32), publicKey: nil)
                .publicKey.rawRepresentation
            return Fixture.akpKeySetEntry(kid: Fixture.akpThumbprint(pub: pub), pub: .bytes(Array(pub)))
        }
        let set = TestCBOR.array(entries).data
        #expect((15_000...16_384).contains(set.count))
        #expect(IdentityKeySetParser.parse(set)?.count == 6)
    }

    /// alg is required on an AKP entry and optional on an EC2 one, which is an ES256 key without it.
    @Test
    func anEC2EntryWithoutAlgIsAnES256Key() throws {
        let keys = try #require(IdentityKeySetParser.parse(TestCBOR.array([Fixture.keySetEntry(alg: nil)]).data))
        #expect(keys[Fixture.goldenKID]?.algorithm == .es256)
    }

    /// The kid is opaque for both kinds of key: the parser does not compare it with the key's thumbprint, so the lookup
    /// answers for exactly the kid the set gives.
    @Test
    func theKidIsNotComparedWithTheThumbprint() throws {
        let kid = Data("not-the-thumbprint".utf8)
        #expect(kid != Fixture.mlDSAKID)
        let keys = try #require(IdentityKeySetParser.parse(TestCBOR.array([Fixture.akpKeySetEntry(kid: kid)]).data))
        #expect(keys.count == 1)
        #expect(keys[kid]?.mlDSA87 == Fixture.mlDSAPublicKey)
        #expect(keys[Fixture.mlDSAKID] == nil)
    }

    @Test
    func otherLabelsOnAnAKPEntryAreIgnored() throws {
        let entry = Fixture.akpKeySetEntry(extra: [(.uint(4), .array([.uint(2)])), (.text("note"), .text("x")),
                                                   (.nint(9), .uint(0))])
        let keys = try #require(IdentityKeySetParser.parse(TestCBOR.array([entry]).data))
        #expect(keys[Fixture.mlDSAKID]?.mlDSA87 == Fixture.mlDSAPublicKey)
    }

    /// Entries the parser skips. Each one comes before a good golden entry under its own kid, so a parser that kept it would
    /// return two keys.
    enum UnusableEntry: String, CaseIterable, Sendable {
        case noKid, emptyKid, kty3, crv2, x31Bytes, offCurve, repeatedIgnoredLabel, notAMap
        case ec2AlgMLDSA87, ec2AlgES384, ec2AlgText
        case akpNoKid, akpEmptyKid, akpNoAlg, akpAlgES256, akpAlgMLDSA44, akpAlgMLDSA65, akpAlgText, akpAlgPositive50
        case akpNoPub, akpPub2591Bytes, akpPub2593Bytes, akpTextPub, akpRepeatedAlg, akpRepeatedPub, akpWithEC2Members
        case okpWithAKPMembers

        var entry: TestCBOR {
            let kid = Data("unusable-kid".utf8)
            let y = CatalogV2Fixture.idpPublicKeyX963[33..<65]
            switch self {
            case .noKid: return CatalogV2Fixture.keySetEntry(kid: nil)
            case .emptyKid: return CatalogV2Fixture.keySetEntry(kid: Data())
            case .kty3: return CatalogV2Fixture.keySetEntry(kid: kid, kty: .uint(3))
            case .crv2: return CatalogV2Fixture.keySetEntry(kid: kid, crv: .uint(2))
            case .x31Bytes: return CatalogV2Fixture.keySetEntry(kid: kid, x: CatalogV2Fixture.idpPublicKeyX963[1..<32])
            case .offCurve:
                var offCurve = Data(y)
                offCurve[offCurve.startIndex] ^= 0x01
                return CatalogV2Fixture.keySetEntry(kid: kid, y: offCurve)
            // No label may appear twice, alg (3) included.
            case .repeatedIgnoredLabel: return CatalogV2Fixture.keySetEntry(kid: kid, extra: [(.uint(3), .nint(6))])
            case .notAMap: return .array([.bytes(Array(kid))])
            // An EC2 key listed for another algorithm is not an ES256 key.
            case .ec2AlgMLDSA87: return CatalogV2Fixture.keySetEntry(kid: kid, alg: .nint(49))
            case .ec2AlgES384: return CatalogV2Fixture.keySetEntry(kid: kid, alg: .nint(34))
            case .ec2AlgText: return CatalogV2Fixture.keySetEntry(kid: kid, alg: .text("ES256"))
            case .akpNoKid: return CatalogV2Fixture.akpKeySetEntry(kid: nil)
            case .akpEmptyKid: return CatalogV2Fixture.akpKeySetEntry(kid: Data())
            case .akpNoAlg: return CatalogV2Fixture.akpKeySetEntry(kid: kid, alg: nil)
            case .akpAlgES256: return CatalogV2Fixture.akpKeySetEntry(kid: kid, alg: .nint(6))
            case .akpAlgMLDSA44: return CatalogV2Fixture.akpKeySetEntry(kid: kid, alg: .nint(47))
            case .akpAlgMLDSA65: return CatalogV2Fixture.akpKeySetEntry(kid: kid, alg: .nint(48))
            case .akpAlgText: return CatalogV2Fixture.akpKeySetEntry(kid: kid, alg: .text("ML-DSA-87"))
            case .akpAlgPositive50: return CatalogV2Fixture.akpKeySetEntry(kid: kid, alg: .uint(50))
            case .akpNoPub: return CatalogV2Fixture.akpKeySetEntry(kid: kid, pub: nil)
            case .akpPub2591Bytes:
                return CatalogV2Fixture.akpKeySetEntry(kid: kid, pub: .bytes(Array(CatalogV2Fixture.mlDSAPublicKey.dropLast())))
            case .akpPub2593Bytes:
                return CatalogV2Fixture.akpKeySetEntry(kid: kid, pub: .bytes(Array(CatalogV2Fixture.mlDSAPublicKey) + [0]))
            case .akpTextPub: return CatalogV2Fixture.akpKeySetEntry(kid: kid, pub: .text("pub"))
            case .akpRepeatedAlg: return CatalogV2Fixture.akpKeySetEntry(kid: kid, extra: [(.uint(3), .nint(49))])
            case .akpRepeatedPub:
                return CatalogV2Fixture.akpKeySetEntry(kid: kid, extra: [(.nint(0), .bytes(Array(CatalogV2Fixture.mlDSAPublicKey)))])
            // kty AKP and alg ML-DSA-87 over an EC2 key's members: −1 is a crv, not a pub.
            case .akpWithEC2Members: return CatalogV2Fixture.keySetEntry(kid: kid, kty: .uint(7), alg: .nint(49))
            case .okpWithAKPMembers: return CatalogV2Fixture.akpKeySetEntry(kid: kid, kty: .uint(1))
            }
        }
    }

    @Test(arguments: UnusableEntry.allCases)
    func skipsAnUnusableEntryBesideAGoodOne(_ unusable: UnusableEntry) throws {
        let set = TestCBOR.array([unusable.entry, Fixture.keySetEntry()]).data
        let keys = try #require(IdentityKeySetParser.parse(set))
        #expect(keys.count == 1)
        #expect(try #require(keys[Fixture.goldenKID]?.es256).x963Representation == Fixture.idpPublicKeyX963)
    }

    /// The same entries beside a good ML-DSA-87 entry, as after the cutover, when the set lists no ES256 key.
    @Test(arguments: UnusableEntry.allCases)
    func skipsAnUnusableEntryBesideAGoodAKPOne(_ unusable: UnusableEntry) throws {
        let set = TestCBOR.array([unusable.entry, Fixture.akpKeySetEntry()]).data
        let keys = try #require(IdentityKeySetParser.parse(set))
        #expect(keys.count == 1)
        #expect(keys[Fixture.mlDSAKID]?.mlDSA87 == Fixture.mlDSAPublicKey)
    }

    /// A set that cannot be used at all.
    enum UnusableSet: String, CaseIterable, Sendable {
        case onlyUnusableEntries, emptyArray, mapAtTheTop, trailingByte, goldenKidTwice, taggedArray, empty
        case anEC2AndAnAKPEntryShareAKid, onlyUnusableAKPEntries

        var data: Data {
            switch self {
            case .onlyUnusableEntries:
                return TestCBOR.array([IdentityKeySetParserTests.UnusableEntry.noKid.entry,
                                       IdentityKeySetParserTests.UnusableEntry.offCurve.entry]).data
            case .emptyArray: return TestCBOR.array([]).data
            case .mapAtTheTop: return Data(CatalogV2Fixture.goldenKeySet.dropFirst())
            case .trailingByte: return CatalogV2Fixture.goldenKeySet + Data([0x00])
            case .goldenKidTwice:
                let other = CatalogV2Fixture.livePublicKeyX963
                return TestCBOR.array([CatalogV2Fixture.keySetEntry(),
                                       CatalogV2Fixture.keySetEntry(x: other[1..<33], y: other[33..<65])]).data
            case .taggedArray: return TestCBOR.tag(18, .array([CatalogV2Fixture.keySetEntry()])).data
            case .empty: return Data()
            case .anEC2AndAnAKPEntryShareAKid:
                return TestCBOR.array([CatalogV2Fixture.keySetEntry(),
                                       CatalogV2Fixture.akpKeySetEntry(kid: CatalogV2Fixture.goldenKID)]).data
            case .onlyUnusableAKPEntries:
                return TestCBOR.array([IdentityKeySetParserTests.UnusableEntry.akpNoAlg.entry,
                                       IdentityKeySetParserTests.UnusableEntry.akpPub2591Bytes.entry]).data
            }
        }
    }

    @Test(arguments: UnusableSet.allCases)
    func anUnusableSetIsNil(_ unusable: UnusableSet) {
        #expect(IdentityKeySetParser.parse(unusable.data) == nil)
    }
}

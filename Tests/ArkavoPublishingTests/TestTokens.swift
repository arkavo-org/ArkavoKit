import ArkavoCatalog
import Foundation
import XCTest
@testable import ArkavoPublishing

/// Arkavo session tokens and the subjects tests sign in as.
enum TestTokens {
    /// The subject the fixture passkey attestation names.
    static let sub = "0a1b2c3d-0000-4000-8000-000000000001"
    /// Another account's subject, for tests that don't sign anything.
    static let owner = "0b2c3d4e-0000-4000-8000-000000000002"

    /// An unsigned CWT whose claims are {2: sub, 4: exp}, so `CWTSubject.sub` and `isUnexpired` work.
    /// CBOR tag 61, COSE_Sign1 tag 18, a 4-array whose third element is the claims-map byte string.
    /// - Parameter exp: Left out, the token has no `exp` claim.
    /// - Parameter iat: When identity minted the token (claim key 6). Left out, the token has no `iat` claim.
    /// - Parameter entitlements: Adds the text-keyed claim `arkavo_entitlements` as an array of text strings
    ///   (empty for none). Left nil, the claim is absent, as in a token that predates it.
    /// - Parameter rawEntitlements: Adds the claim with these raw CBOR bytes as its value instead, for a value
    ///   that is not an array of text.
    /// - Parameter patreon: Adds the text-keyed claim `arkavo_patreon` with this value. Left nil, the claim is
    ///   absent, as in a token minted before a Patreon link.
    /// - Parameter appleLinked: Adds the text-keyed claim `arkavo_apple_linked` with this value, a boolean as
    ///   identity writes it. Left nil, the claim is absent.
    static func token(sub: String, exp: UInt32? = nil, iat: UInt32? = nil, entitlements: [String]? = nil,
                      rawEntitlements: [UInt8]? = nil, patreon: TestCBOR? = nil,
                      appleLinked: TestCBOR? = nil) -> String {
        var pairs: [UInt8] = [0x02] + TestCBOR.text(sub).bytes
        var count = 1
        if let exp {
            // Always the 4-byte form, as identity writes it.
            pairs += [0x04, 0x1A] + (0 ..< 4).reversed().map { UInt8(truncatingIfNeeded: exp >> ($0 * 8)) }
            count += 1
        }
        if let iat {
            pairs += [0x06, 0x1A] + (0 ..< 4).reversed().map { UInt8(truncatingIfNeeded: iat >> ($0 * 8)) }
            count += 1
        }
        if let value = rawEntitlements ?? entitlements.map({ TestCBOR.array($0.map(TestCBOR.text)).bytes }) {
            pairs += TestCBOR.text("arkavo_entitlements").bytes + value
            count += 1
        }
        if let patreon {
            pairs += TestCBOR.text("arkavo_patreon").bytes + patreon.bytes
            count += 1
        }
        if let appleLinked {
            pairs += TestCBOR.text("arkavo_apple_linked").bytes + appleLinked.bytes
            count += 1
        }
        return token(claimsMap: TestCBOR.head(5, UInt64(count)) + pairs)
    }

    /// An unsigned CWT whose claims map holds `rawPairs` in order, each the CBOR bytes of a key and its value, for
    /// claims `token(sub:...)` doesn't write.
    static func token(rawPairs: [[UInt8]]) -> String {
        token(claimsMap: TestCBOR.head(5, UInt64(rawPairs.count)) + rawPairs.flatMap { $0 })
    }

    /// A device token of `account`, with a readable name.
    static func deviceToken(account: String, name: String) -> String {
        token(rawPairs: [TestCBOR.text("arkavo_account_id").bytes + TestCBOR.text(account).bytes,
                         TestCBOR.text("name").bytes + TestCBOR.text(name).bytes])
    }

    /// The claim `cnf` as identity writes it into a device token: `key` (an uncompressed P-256 point) as a COSE_Key,
    /// whose members `members` replaces, or leaves out when empty, and the key's ID.
    static func confirmation(_ key: Data, keyID: String, replacing members: [UInt8: [UInt8]] = [:]) -> [UInt8] {
        let kid = TestCBOR.bytes(Array(keyID.utf8))
        // kty: EC2, kid, alg: ES256, crv: P-256, x, y.
        let written: [(UInt8, [UInt8])] = [
            (0x01, [0x02]), (0x02, kid), (0x03, [0x26]), (0x20, [0x01]),
            (0x21, TestCBOR.bytes(Array(key.dropFirst().prefix(32)))), (0x22, TestCBOR.bytes(Array(key.suffix(32)))),
        ]
        let cose = written.map { ($0, members[$0] ?? $1) }.filter { !$1.isEmpty }.map { [$0] + $1 }
        return [0x08] + TestCBOR.head(5, 2) + [0x01] + TestCBOR.head(5, UInt64(cose.count)) + cose.flatMap { $0 }
            + [0x02] + kid
    }

    private static func token(claimsMap claims: [UInt8]) -> String {
        let cose: [UInt8] = [0x84] + TestCBOR.bytes([0xA0]) + [0xA0] + TestCBOR.bytes(claims) + TestCBOR.bytes([0x00])
        return Base64URL.encode(Data([0xD8, 0x3D, 0xD2] + cose))
    }
}

/// Just enough CBOR to write test claims: unsigned integers, text, booleans, arrays and text-keyed maps.
indirect enum TestCBOR {
    case uint(UInt64)
    case text(String)
    case bool(Bool)
    case array([TestCBOR])
    case map([(String, TestCBOR)])

    var bytes: [UInt8] {
        switch self {
        case let .uint(value): Self.head(0, value)
        case let .text(text): Self.head(3, UInt64(text.utf8.count)) + Array(text.utf8)
        case let .bool(value): [value ? 0xF5 : 0xF4]
        case let .array(items): Self.head(4, UInt64(items.count)) + items.flatMap(\.bytes)
        case let .map(pairs): Self.head(5, UInt64(pairs.count)) + pairs.flatMap { TestCBOR.text($0.0).bytes + $0.1.bytes }
        }
    }

    /// A byte string.
    static func bytes(_ value: [UInt8]) -> [UInt8] { head(2, UInt64(value.count)) + value }

    /// The major type and its argument in the shortest form.
    static func head(_ major: UInt8, _ value: UInt64) -> [UInt8] {
        let type = major << 5
        switch value {
        case ..<24: return [type | UInt8(value)]
        case ..<0x100: return [type | 24, UInt8(value)]
        case ..<0x1_0000: return [type | 25] + (0 ..< 2).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        case ..<0x1_0000_0000: return [type | 26] + (0 ..< 4).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        default: return [type | 27] + (0 ..< 8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
    }
}

final class TestTokensTests: XCTestCase {
    func testFixtureTokenCarriesSubAndExp() {
        let exp: UInt32 = 2_000_000_000
        let token = TestTokens.token(sub: TestTokens.sub, exp: exp)
        XCTAssertEqual(CWTSubject.sub(fromToken: token), TestTokens.sub)
        XCTAssertTrue(CWTSubject.isUnexpired(token, now: Int64(exp) - 1))
        XCTAssertFalse(CWTSubject.isUnexpired(token, now: Int64(exp)))
    }
}

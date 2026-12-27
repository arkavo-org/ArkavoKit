import Foundation
import XCTest
@testable import ArkavoPublishing

/// What a device token says of the App Attest key that minted it.
final class DeviceTokenClaimsTests: XCTestCase {
    private static let account = TestTokens.sub
    /// Standard base64 with `+`, `/` and padding, as App Attest returns a key's ID.
    private static let key = Data(repeating: 0xFB, count: 32).base64EncodedString()
    private static let appID = "ABCDE12345.com.example.studio"
    /// The SHA-256 of `appID`.
    private static let appIDHash = "482f7a954e3a2a279af51ae40653692d3971b8dbb2e2740d07a1140893ca801a"

    private static let written: [(String, [UInt8])] = [
        ("type", TestCBOR.text("device").bytes), ("class", TestCBOR.text("attested").bytes),
        ("attestation_expiry", TestCBOR.uint(4_000_000_000).bytes), ("device_id", TestCBOR.text(key).bytes),
        ("app_id_hash", TestCBOR.text(appIDHash).bytes), ("app_env", TestCBOR.text("production").bytes),
    ]

    /// `written` with `member` changed to `value`, or left out.
    private static func changing(_ member: String, to value: [UInt8]?) -> [(String, [UInt8])] {
        written.compactMap { name, old in
            guard name == member else { return (name, old) }
            return value.map { (name, $0) }
        }
    }

    private static func claims(_ npe: [(String, [UInt8])], account: String? = account) -> DeviceTokenClaims {
        let map = TestCBOR.head(5, UInt64(npe.count)) + npe.flatMap { TestCBOR.text($0.0).bytes + $0.1 }
        var pairs = [[0x02] + TestCBOR.text(Self.account).bytes]
        if let account { pairs.append(TestCBOR.text("arkavo_account_id").bytes + TestCBOR.text(account).bytes) }
        pairs.append(TestCBOR.text("arkavo_npe").bytes + map)
        return DeviceTokenClaims(token: TestTokens.token(rawPairs: pairs))
    }

    func testReadsTheKeyTheAccountAndTheApp() {
        let claims = Self.claims(Self.written)
        XCTAssertEqual(claims.account, Self.account)
        XCTAssertEqual(claims.keyID, Self.key)
        XCTAssertEqual(claims.appIDHash, Self.appIDHash)
        XCTAssertEqual(claims.environment, "production")
        XCTAssertTrue(claims.belong(to: Self.key, of: Self.account))
        XCTAssertTrue(claims.accept(appID: Self.appID))

        XCTAssertFalse(claims.belong(to: "another key", of: Self.account))
        XCTAssertFalse(claims.belong(to: Self.key, of: TestTokens.owner))
        XCTAssertFalse(claims.accept(appID: "ABCDE12345.com.example.another"))
    }

    func testOnlyTheAppWhoseHashTheTokenHoldsIsAccepted() {
        let text = { TestCBOR.text($0).bytes }
        let changes: [(String, [UInt8]?, accepted: Bool, environment: String?)] = [
            ("app_id_hash", nil, false, "production"),
            ("app_id_hash", text(String(repeating: "0", count: 64)), false, "production"),
            ("app_id_hash", text(Self.appIDHash.uppercased()), false, "production"),
            ("app_id_hash", TestCBOR.bool(true).bytes, false, "production"),
            // The environment is the token's own word for it, and says nothing of the app.
            ("app_env", nil, true, nil), ("app_env", text("development"), true, "development"),
            ("app_env", text("Production"), true, "Production"), ("app_env", TestCBOR.uint(1).bytes, true, nil),
        ]
        for (member, value, accepted, environment) in changes {
            let label = "\(member): \(String(describing: value))"
            let claims = Self.claims(Self.changing(member, to: value))
            XCTAssertEqual(claims.accept(appID: Self.appID), accepted, label)
            XCTAssertEqual(claims.environment, environment, label)
            XCTAssertTrue(claims.belong(to: Self.key, of: Self.account), "\(label): it is still that key's token")
        }
    }

    func testATokenThatDoesNotNameItsKeyBelongsToNone() {
        let text = { TestCBOR.text($0).bytes }
        let cases: [(String, DeviceTokenClaims)] = [
            ("no key", Self.claims(Self.changing("device_id", to: nil))),
            ("a key in bytes", Self.claims(Self.changing("device_id", to: TestCBOR.bytes(Array(Self.key.utf8))))),
            ("not a device's token", Self.claims(Self.changing("type", to: text("agent")))),
            ("no type", Self.claims(Self.changing("type", to: nil))),
            ("another account", Self.claims(Self.written, account: TestTokens.owner)),
            ("no account", Self.claims(Self.written, account: nil)),
            ("no device", DeviceTokenClaims(token: TestTokens.token(sub: Self.account))),
            ("no token", DeviceTokenClaims(token: "not-a-cwt")),
        ]
        for (label, claims) in cases { XCTAssertFalse(claims.belong(to: Self.key, of: Self.account), label) }
    }
}

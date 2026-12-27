import XCTest
@testable import ArkavoPublishing

final class CWTSubjectTests: XCTestCase {
    /// Hand-encode: tag61( tag18( [ bstr(protected), map(unprotected)=={}, bstr(claims), bstr(sig) ] ) )
    /// claims map: {1: "identity.arkavo.net", 2: sub}
    private func makeCWT(sub: String, extra: [UInt8] = []) -> String {
        func tstr(_ s: String) -> [UInt8] {
            let b = Array(s.utf8); precondition(b.count < 24); return [0x60 + UInt8(b.count)] + b
        }
        func bstr(_ b: [UInt8]) -> [UInt8] {
            precondition(b.count < 256)
            return b.count < 24 ? [0x40 + UInt8(b.count)] + b : [0x58, UInt8(b.count)] + b
        }
        let pairCount: UInt8 = extra.isEmpty ? 2 : 3
        let claims: [UInt8] = [0xA0 + pairCount, 0x01] + tstr("identity.arkavo.net") + [0x02] + tstr(sub) + extra
        let cose: [UInt8] = [0x84] + bstr([0xA1, 0x01, 0x26]) + [0xA0] + bstr(claims) + bstr([0x00, 0x01])
        let cwt: [UInt8] = [0xD8, 0x3D, 0xD2] + cose // tag 61, tag 18
        return Data(cwt).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func testExtractsSubClaim() {
        XCTAssertEqual(CWTSubject.sub(fromToken: makeCWT(sub: "arkavo:abc-123")), "arkavo:abc-123")
    }

    func testUnexpiredRequiresFutureExp() {
        XCTAssertFalse(CWTSubject.isUnexpired(makeCWT(sub: "arkavo:x"), now: 1_700_000_000))
        // exp 2_000_000_000 = 0x77359400 (CBOR uint32 0x1A)
        XCTAssertTrue(CWTSubject.isUnexpired(makeCWT(sub: "arkavo:x", extra: [0x04, 0x1A, 0x77, 0x35, 0x94, 0x00]), now: 1_700_000_000))
        XCTAssertFalse(CWTSubject.isUnexpired(makeCWT(sub: "arkavo:x", extra: [0x04, 0x00]), now: 1_700_000_000))
    }

    func testGarbageReturnsNil() {
        XCTAssertNil(CWTSubject.sub(fromToken: "not-a-cwt"))
        XCTAssertNil(CWTSubject.sub(fromToken: ""))
    }

    func testSkipsNonUIntClaimKeys() {
        // claims map: {-1: "x", 2: "arkavo:me"} — a negative key precedes sub
        func tstr(_ s: String) -> [UInt8] { [0x60 + UInt8(s.utf8.count)] + Array(s.utf8) }
        func bstr(_ b: [UInt8]) -> [UInt8] { [0x40 + UInt8(b.count)] + b }
        let claims: [UInt8] = [0xA2, 0x20] + tstr("x") + [0x02] + tstr("arkavo:me")
        let cose: [UInt8] = [0x84] + bstr([0xA1, 0x01, 0x26]) + [0xA0] + bstr(claims) + bstr([0x00])
        let token = Data([0xD8, 0x3D, 0xD2] + cose).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(CWTSubject.sub(fromToken: token), "arkavo:me")
    }

    /// Encode raw CBOR bytes as the unpadded-base64url token string the reader expects.
    private func token(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Malformed-but-plausible tokens with oversized 8-byte length/count fields (and a map-count overflow) must return
    /// nil and not trap. A trap ends the test run, rather than failing an assertion.
    func testMalformedLengthsReturnNilWithoutCrashing() {
        // 1. Oversized payload bstr length: head 0x5B with 0xFFFFFFFFFFFFFFFF (> Int.max).
        //    tag61 tag18 [ bstr(protected), {}, bstr(huge), bstr(00) ]
        //    D8 3D = tag 61, D2 = tag 18, 84 = array(4), 40 = bstr(0) protected, A0 = map(0) unprotected,
        //    5B FF..FF = bstr with 8-byte length 0xFFFFFFFFFFFFFFFF, then 41 00 = trailing bstr(1).
        XCTAssertNil(CWTSubject.sub(fromToken: token(
            [0xD8, 0x3D, 0xD2, 0x84, 0x40, 0xA0, 0x5B,
             0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x41, 0x00])))

        // 2. Oversized claims-map count: payload bstr contains a map header 0xBB with an
        //    8-byte count 0xFFFFFFFFFFFFFFFF. bstr(claims) is 0x49 (len 9) wrapping the map header.
        let claimsMapHuge: [UInt8] = [0xBB, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        let cose2: [UInt8] = [0x84, 0x40, 0xA0,
                              0x40 + UInt8(claimsMapHuge.count)] + claimsMapHuge + [0x41, 0x00]
        XCTAssertNil(CWTSubject.sub(fromToken: token([0xD8, 0x3D, 0xD2] + cose2)))

        // 3. Map-count overflow in an inner/unprotected map: count 0x8000000000000001
        //    (twice the count overflows).
        //    D8 3D D2 84 40 BB 80 00 00 00 00 00 00 01 — unprotected map with overflow count.
        XCTAssertNil(CWTSubject.sub(fromToken: token(
            [0xD8, 0x3D, 0xD2, 0x84, 0x40, 0xBB,
             0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01])))

        // 4. Oversized array count: 0x9B with 8-byte count 0xFFFFFFFFFFFFFFFF.
        //    D8 3D D2 9B FF FF FF FF FF FF FF FF
        XCTAssertNil(CWTSubject.sub(fromToken: token(
            [0xD8, 0x3D, 0xD2, 0x9B,
             0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])))

        // 5. Oversized bstr key length inside the claims map: a valid map(1) whose first key is a
        //    bstr with 8-byte length 0xFFFFFFFFFFFFFFFF (0x5B FF..FF). The reader restores position
        //    on the non-uint key and skipItem() must bounds-check the oversized length, not trap.
        let claimsBadKey: [UInt8] = [0xA1, 0x5B,
                                     0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        let cose5: [UInt8] = [0x84, 0x40, 0xA0,
                              0x40 + UInt8(claimsBadKey.count)] + claimsBadKey + [0x41, 0x00]
        XCTAssertNil(CWTSubject.sub(fromToken: token([0xD8, 0x3D, 0xD2] + cose5)))
    }

    // MARK: - arkavo_entitlements

    func testEntitlementsAreReadFromTheTextKeyedClaim() {
        let list = ["https://example.com/attr/creator/value/publish", "other"]
        let signed = TestTokens.token(sub: "arkavo:me", exp: 2_000_000_000, entitlements: list)
        XCTAssertEqual(CWTSubject.entitlements(fromToken: signed), list)
        // The integer-keyed claims still read around it.
        XCTAssertEqual(CWTSubject.sub(fromToken: signed), "arkavo:me")
        XCTAssertTrue(CWTSubject.isUnexpired(signed, now: 1_700_000_000))
        // It reads without an `exp` too.
        XCTAssertEqual(CWTSubject.entitlements(fromToken: TestTokens.token(sub: "arkavo:me", entitlements: ["a"])), ["a"])
    }

    func testAnEmptyEntitlementsArrayIsEmptyNotNil() {
        let token = TestTokens.token(sub: "arkavo:me", exp: 2_000_000_000, entitlements: [])
        XCTAssertEqual(CWTSubject.entitlements(fromToken: token), [])
    }

    func testEntitlementsAreNilWhenTheClaimIsAbsentOrTheTokenUnreadable() {
        XCTAssertNil(CWTSubject.entitlements(fromToken: TestTokens.token(sub: "arkavo:me", exp: 2_000_000_000)))
        XCTAssertNil(CWTSubject.entitlements(fromToken: makeCWT(sub: "arkavo:me")))
        XCTAssertNil(CWTSubject.entitlements(fromToken: "not-a-cwt"))
        XCTAssertNil(CWTSubject.entitlements(fromToken: ""))
    }

    func testEntitlementsAreNilWhenTheValueIsNotAnArrayOfText() {
        func entitlements(_ raw: [UInt8]) -> [String]? {
            CWTSubject.entitlements(fromToken: TestTokens.token(sub: "arkavo:me", exp: 2_000_000_000, rawEntitlements: raw))
        }
        XCTAssertNil(entitlements([0x61, 0x61]), "a text string")
        XCTAssertNil(entitlements([0x01]), "an integer")
        XCTAssertNil(entitlements([0xA1, 0x61, 0x61, 0x61, 0x62]), "a map")
        XCTAssertNil(entitlements([0x82, 0x61, 0x61, 0x01]), "an array holding something other than text")
        XCTAssertNil(entitlements([0x81, 0x41, 0x61]), "an array of byte strings")
        XCTAssertNil(entitlements([0x82, 0x61, 0x61]), "an array whose count runs past the claims")
        XCTAssertEqual(entitlements([0x81, 0x61, 0x61]), ["a"], "the encoding helper itself reads a good array")
    }

    func testIsUnexpiredHandlesLargeUInt64ExpWithoutTrapping() {
        // CBOR map { 4: 0xFFFF_FFFF_FFFF_FFFF } wrapped in tag 61 -> tag 18 -> 4-array
        let claims: [UInt8] = [0xA1, 0x04, 0x1B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        var cose: [UInt8] = [0xD8, 0x3D, 0xD2, 0x84, 0x40, 0xA0, 0x40 + UInt8(claims.count)]
        cose.append(contentsOf: claims)
        cose.append(0x40)
        let token = Data(cose).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertTrue(CWTSubject.isUnexpired(token, now: 1_800_000_000))
    }

    func testWalkClaimsRewindsOnMismatchedUIntClaimType() {
        // Map with 2 pairs: key 4 -> text "bad", key 2 -> text "arkavo:ok"
        let claims: [UInt8] = [
            0xA2,
            0x04, 0x63, 0x62, 0x61, 0x64,
            0x02, 0x69, 0x61, 0x72, 0x6B, 0x61, 0x76, 0x6F, 0x3A, 0x6F, 0x6B,
        ]
        var cose: [UInt8] = [0xD8, 0x3D, 0xD2, 0x84, 0x40, 0xA0, 0x40 + UInt8(claims.count)]
        cose.append(contentsOf: claims)
        cose.append(0x40)
        let token = Data(cose).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertFalse(CWTSubject.isUnexpired(token, now: 1_800_000_000))
        XCTAssertEqual(CWTSubject.sub(fromToken: token), "arkavo:ok")
    }
}

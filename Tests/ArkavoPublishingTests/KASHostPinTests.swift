@testable import ArkavoPublishing
import XCTest

/// The key server check: a file or a document names a KAS, and only the trusted one gets a request.
final class KASHostPinTests: XCTestCase {
    func testAcceptsThePlatformKAS() throws {
        for urlString in [
            "https://platform.arkavo.net",
            "https://platform.arkavo.net/kas",
            "https://PLATFORM.Arkavo.net/kas",
            "https://platform.arkavo.net:443/kas",
        ] {
            let url = try TrustedKAS.test.require(urlString)
            XCTAssertEqual(url.host?.lowercased(), "platform.arkavo.net", urlString)
        }
    }

    func testRefusesEveryOtherKAS() {
        for urlString in [
            "http://platform.arkavo.net/kas",
            "https://kas.example.com/kas",
            "https://platform.arkavo.net.evil.example/kas",
            "https://evilplatform.arkavo.net/kas",
            "https://arkavo.net/kas",
            "https://platform.arkavo.net@evil.example/kas",
            "https://platform.arkavo.net:pw@evil.example/kas",
            "https://user@platform.arkavo.net/kas",
            "https://platform.arkavo.net:8443/kas",
            "http://localhost:8080/kas",
            "Unknown",
            "",
            "not a url",
        ] {
            XCTAssertThrowsError(try TrustedKAS.test.require(urlString), urlString) { error in
                XCTAssertEqual(error as? KASAccessError, .untrustedKAS, urlString)
            }
        }
    }

    func testRequestsGoToThePlatformItself() throws {
        // Never a file's or a document's KAS URL, whose path the check allows.
        XCTAssertEqual(TrustedKAS.test.platformURL, "https://platform.arkavo.net")
        XCTAssertEqual(try TrustedKAS.test.require(TrustedKAS.test.platformURL).absoluteString, TrustedKAS.test.platformURL)
    }

    func testASessionTokenIsSentOnlyWhenItCanBe() throws {
        let token = TestTokens.token(sub: TestTokens.sub, exp: 2_000)
        XCTAssertEqual(try TrustedKAS.requireSessionToken(token, now: 1_000), token)
        XCTAssertThrowsError(try TrustedKAS.requireSessionToken(token, now: 2_000)) {
            XCTAssertEqual($0 as? KASAccessError, .sessionExpired)
        }
        for missing in [nil, ""] {
            XCTAssertThrowsError(try TrustedKAS.requireSessionToken(missing, now: 1_000)) {
                XCTAssertEqual($0 as? KASAccessError, .notAuthenticated)
            }
        }
    }
}

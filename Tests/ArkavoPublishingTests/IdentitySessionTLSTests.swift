import XCTest
@testable import ArkavoPublishing

/// The sessions this module opens or offers. Their calls carry the session token, so none may negotiate TLS below 1.3.
final class IdentitySessionTLSTests: XCTestCase {
    func testKeyServerSessionRefusesTLSBelow1_3AndKeepsItsRules() {
        let session = OpenTDFCatalogKASClient.makeSession()
        let configuration = session.configuration
        XCTAssertEqual(configuration.tlsMinimumSupportedProtocolVersion, .TLSv13)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 30)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertTrue(configuration.httpCookieStorage !== HTTPCookieStorage.shared)
        XCTAssertTrue(configuration.urlCache == nil || configuration.urlCache !== URLCache.shared)
        XCTAssertNotNil(session.delegate, "the delegate is what refuses redirects")
    }

    /// Two sessions built from the helper must not share a cookie jar: identity keeps a device-check challenge
    /// and a catalog sign-in's state in the server session a cookie names.
    func testEveryIdentityConfigurationHasACookieJarOfItsOwn() {
        let first = URLSessionConfiguration.identityEphemeral
        let second = URLSessionConfiguration.identityEphemeral
        XCTAssertTrue(first !== second)
        XCTAssertNotNil(first.httpCookieStorage)
        XCTAssertTrue(first.httpCookieStorage !== second.httpCookieStorage)
        XCTAssertTrue(first.httpCookieStorage !== HTTPCookieStorage.shared)
        XCTAssertEqual(first.tlsMinimumSupportedProtocolVersion, .TLSv13)
    }

    /// Only the TLS floor sets it apart from the configuration it starts from.
    func testRaisingTheFloorKeepsTheRestOfAConfiguration() {
        let (raised, plain) = (URLSessionConfiguration.default.requiringTLS13(), URLSessionConfiguration.default)
        XCTAssertEqual(raised.tlsMinimumSupportedProtocolVersion, .TLSv13)
        XCTAssertTrue(raised.httpCookieStorage === HTTPCookieStorage.shared)
        XCTAssertTrue(raised.urlCache === URLCache.shared)
        XCTAssertEqual(raised.httpShouldSetCookies, plain.httpShouldSetCookies)
        XCTAssertEqual(raised.httpCookieAcceptPolicy, plain.httpCookieAcceptPolicy)
        XCTAssertEqual(raised.requestCachePolicy, plain.requestCachePolicy)
        XCTAssertEqual(raised.timeoutIntervalForRequest, plain.timeoutIntervalForRequest)
        XCTAssertEqual(raised.timeoutIntervalForResource, plain.timeoutIntervalForResource)
        XCTAssertEqual(raised.waitsForConnectivity, plain.waitsForConnectivity)
    }
}

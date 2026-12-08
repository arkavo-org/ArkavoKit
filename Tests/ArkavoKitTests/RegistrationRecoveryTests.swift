import AuthenticationServices
import CryptoKit
import Foundation
import XCTest
@testable import ArkavoSocial

/// A whole registration (`registerAccount`) against scripted identity replies, a scripted App Attest
/// and a scripted passkey sheet (#109). No test makes a real App Attest key or passkey.
@MainActor
final class RegistrationRecoveryTests: XCTestCase {
    static let account = UUID(uuidString: "6F9619FF-8B86-4011-B42D-00C04FC964FF")!
    static let registrationToken = TestCWT.token(sub: account.uuidString.lowercased(), cti: [9])
    static let challenge = "YXR0ZXN0LWNoYWxsZW5nZQ"
    /// This app's bundle identifier, as the tests' client sees it.
    static let thisApp = "com.arkavo.test-app"

    static let attestChallenge: ScriptedHTTP.Outcome = .status(200, #"{"challenge":"\#(challenge)"}"#)
    static let attestAccepted: ScriptedHTTP.Outcome = .status(200, "{}")
    static var registrationOptions: ScriptedHTTP.Outcome {
        let userID = withUnsafeBytes(of: account.uuid) { Data($0) }.base64URLEncodedString()
        return .status(200, """
        {"publicKey":{"challenge":"cmVnaXN0ZXI","rp":{"name":"Arkavo","id":"identity.example.test"},\
        "user":{"id":"\(userID)","name":"alice","displayName":"alice"},\
        "pubKeyCredParams":[{"alg":-7,"type":"public-key"}]}}
        """)
    }
    static let registered: ScriptedHTTP.Outcome = .answer(200, "{}", headers: ["X-Auth-Token": registrationToken])
    /// The session open after a registration, refused: the registration ends without a session.
    static let openRefused: ScriptedHTTP.Outcome = .status(401, #"{"error":"passkey_assertion_required"}"#)

    /// The requests one preflight and one ceremony send, up to the finish.
    static let ceremonyPaths = ["/device-check/register-challenge", "/device-check/register-attest", "/register/alice", "/register"]

    static let signInToken = TestCWT.token(sub: account.uuidString.lowercased(), cti: [7])
    static let signInOptions: ScriptedHTTP.Outcome = .status(200, #"{"publicKey":{"challenge":"c2lnbi1pbg","rpId":"identity.example.test"}}"#)
    static let signedIn: ScriptedHTTP.Outcome = .status(200, #"{"token":"\#(signInToken)","handle":"alice"}"#)
    static let unknownPasskey: ScriptedHTTP.Outcome = .status(404, "Unknown Passkey")
    /// A recovery sign-in that finds the account, ending without a session.
    static let recovered = [signInOptions, signedIn, openRefused]
    static let signInPaths = ["/authenticate", "/authenticate"]

    let clock = TestClock(Date(timeIntervalSince1970: 1_790_000_000))
    let client = makeTestClient()
    let attester = ScriptedAttester()
    let store = FakeCredentialStore()
    let reporter = RecordingReporter()
    var registrations = ScriptedRegistrations()
    var http = ScriptedHTTP([])
    /// Each sign-in sheet's request, and the passkey that answers each (the registration's first by default).
    var signInRequests: [ASAuthorizationPlatformPublicKeyCredentialAssertionRequest] = []
    var signInAnswers: [Result<Data, Error>] = []

    override func setUp() async throws {
        client.appAttester = attester
        client.credentialStore = store
        client.credentialReporter = reporter
        client.appIdentifier = Self.thisApp
        client.passkeySessions = PasskeySessions(store: InMemorySessionStore(), keys: SoftwareSessionKeys(), now: clock.read)
        client.assertionProvider = { [unowned self] request in
            signInRequests.append(request)
            let credentialID = try signInAnswers.isEmpty ? ScriptedRegistrations.credentialID(1) : signInAnswers.removeFirst().get()
            return PasskeyAssertion(
                credentialID: credentialID, rawClientDataJSON: Data("{}".utf8), rawAuthenticatorData: Data([0]),
                signature: Data([1]), userID: withUnsafeBytes(of: Self.account.uuid) { Data($0) }
            )
        }
    }

    /// The registration's requests up to a finish answered with `finish`.
    func scriptFinish(_ finish: ScriptedHTTP.Outcome, then rest: [ScriptedHTTP.Outcome] = []) {
        script([Self.attestChallenge, Self.attestAccepted, Self.registrationOptions, finish] + rest)
    }

    var reported: [Data] { reporter.unknown.map(\.credentialID) }

    func expectUnconfirmed(retryAfter: Date, _ body: () async throws -> some Any,
                           file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("expected registrationUnconfirmed", file: file, line: line)
        } catch let ArkavoError.registrationUnconfirmed(date) {
            XCTAssertEqual(date, retryAfter, file: file, line: line)
        } catch {
            XCTFail("wrong error: \(error)", file: file, line: line)
        }
    }

    func script(_ outcomes: [ScriptedHTTP.Outcome], registrationErrors: [Error?] = []) {
        http = ScriptedHTTP(outcomes)
        client.httpData = http.perform
        registrations = ScriptedRegistrations(errors: registrationErrors)
        client.registrationProvider = registrations.perform
    }

    func register() async throws -> Registration {
        try await client.registerAccount(handle: "alice", did: "did:key:z6Mktest")
    }

    static func body(of request: URLRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
    }

    // MARK: - The seams (no change in behaviour)

    func testARegistrationRunsThePreflightTheCeremonyAndTheFinishThroughTheSeams() async throws {
        script([Self.attestChallenge, Self.attestAccepted, Self.registrationOptions, Self.registered, Self.openRefused])

        let registration = try await register()

        XCTAssertEqual(registration, Registration(account: Self.account, token: nil, expiresAt: nil, handle: "alice"))
        XCTAssertEqual(http.requests.map(\.url?.path), Self.ceremonyPaths + ["/session"])
        XCTAssertEqual(attester.keysMade, 1)
        XCTAssertEqual(attester.attestedHashes, [Data(SHA256.hash(data: Data(Self.challenge.utf8)))])
        XCTAssertEqual(store.deviceAttestKeyIDs, ["key-1"])
        XCTAssertEqual(Self.body(of: http.requests[1])["key_id"] as? String, "key-1")
        XCTAssertEqual(registrations.requests.count, 1)
        XCTAssertEqual(registrations.requests.first?.name, "alice")
        let finish = Self.body(of: http.requests[3])
        XCTAssertEqual(finish["id"] as? String, ScriptedRegistrations.credentialID(1).base64URLEncodedString())
        XCTAssertEqual(finish["handle"] as? String, "alice")
        XCTAssertEqual(finish["did"] as? String, "did:key:z6Mktest")
        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    /// A cancelled sheet sends no finish and reports nothing: no passkey was made.
    func testACancelledSheetEndsTheRegistrationWithNothingToReport() async {
        script([Self.attestChallenge, Self.attestAccepted, Self.registrationOptions],
               registrationErrors: [ASAuthorizationError(.canceled)])

        do {
            _ = try await register()
            XCTFail("expected the sheet's error")
        } catch let error as ASAuthorizationError {
            XCTAssertEqual(error.code, .canceled)
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(http.requests.map(\.url?.path), Array(Self.ceremonyPaths.dropLast()))
        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    // MARK: - identity's answer to the finish

    func testTheFinishIsClassifiedByIdentitysOwnAnswers() {
        let account = Data(ArkavoClient.accountExistsText.utf8)
        let table: [(Int, String, String?, RegistrationFinish)] = [
            (200, "{}", "tok", .created(token: "tok")),
            (200, "{}", nil, .unknown(created: false)),
            (201, "{}", "", .unknown(created: false)),
            (400, "WebAuthn operation failed: x", nil, .refused(reportsPasskey: true)),
            (400, "", nil, .refused(reportsPasskey: true)),
            (403, #"{"error":"ticket_expired"}"#, nil, .ticketRefused),
            (403, "Device attestation required", nil, .ticketRefused),
            (409, "Username is not available", nil, .refused(reportsPasskey: true)),
            (415, "", nil, .refused(reportsPasskey: true)),
            (422, "Failed to deserialize the JSON body", nil, .refused(reportsPasskey: true)),
            (429, #"{"error":"rate_limited"}"#, nil, .refused(reportsPasskey: true)),
            (429, "", nil, .unknown(created: false)),
            (500, "Deserializing Session failed: x", nil, .refused(reportsPasskey: true)),
            (500, "Deserializing Session failed", nil, .refused(reportsPasskey: true)), // identity 0.52.0
            (500, "Deserializing Session failedx", nil, .unknown(created: false)),
            (500, "Session operation failed: x", nil, .refused(reportsPasskey: true)),
            (401, String(decoding: account, as: UTF8.self), nil, .refused(reportsPasskey: false)), // stored before 0.53.1
            (401, "CWT error: bad key", nil, .unknown(created: false)), // stored before 0.53.1
            (401, "", nil, .unknown(created: false)),
            (500, "Corrupt Session", nil, .unknown(created: false)), // a repeated delivery gets it
            (500, "Missing token", nil, .unknown(created: false)), // before 0.53.1, after the account write
            (500, "Service setup incomplete: credentials table not configured", nil, .unknown(created: false)),
            (503, #"{"error":"timeout"}"#, nil, .unknown(created: false)),
            (503, #"{"error":"registration_pending"}"#, nil, .unknown(created: false)),
            (500, "Database operation failed: timeout", nil, .unknown(created: false)),
            (500, #"{"error":"registered","message":"Account created; sign in"}"#, nil, .unknown(created: true)),
            (502, "<html>", nil, .unknown(created: false)),
            (404, "", nil, .unknown(created: false)),
            (429, "", nil, .unknown(created: false)),
        ]
        for (status, body, token, expected) in table {
            XCTAssertEqual(ArkavoClient.registrationFinish(status: status, body: Data(body.utf8), token: token), expected, "\(status) \(body)")
        }
    }

    func testAnUnknownPasskeyIsFinalOnlyOutsideAnUnconfirmedRegistrationsWindow() {
        let now = clock.now
        let pending = UnconfirmedRegistration(credentialID: Data([1]), notBefore: now.addingTimeInterval(1), created: false)
        XCTAssertTrue(ArkavoClient.unknownPasskeyIsFinal(nil, at: now))
        XCTAssertFalse(ArkavoClient.unknownPasskeyIsFinal(pending, at: now))
        XCTAssertTrue(ArkavoClient.unknownPasskeyIsFinal(pending, at: now.addingTimeInterval(1)))
        var created = pending
        created.created = true
        let day = ArkavoClient.createdAccountGrace
        XCTAssertEqual(day, 86400)
        XCTAssertFalse(ArkavoClient.unknownPasskeyIsFinal(created, at: now.addingTimeInterval(day)))
        XCTAssertTrue(ArkavoClient.unknownPasskeyIsFinal(created, at: now.addingTimeInterval(1 + day)), "no record pins a passkey forever")
    }

    // MARK: - (b) Refused before any write

    func testAWebAuthnRefusalReportsThePasskeyAndSignsNothingIn() async {
        scriptFinish(.status(400, "WebAuthn operation failed: bad attestation"))

        do {
            _ = try await register()
            XCTFail("expected a failure")
        } catch ArkavoError.authenticationFailed {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
        XCTAssertEqual(http.requests.map(\.url?.path), Self.ceremonyPaths)
        XCTAssertTrue(signInRequests.isEmpty)
        XCTAssertTrue(store.unconfirmed.isEmpty)
    }

    /// The ticket retry reports the first passkey before it makes the second.
    func testATicketRefusalReportsThePasskeyThenRepeatsTheCeremonyOnce() async throws {
        script([Self.attestChallenge, Self.attestAccepted, Self.registrationOptions, .status(403, #"{"error":"ticket_expired"}"#),
                Self.attestChallenge, Self.attestAccepted, Self.registrationOptions, Self.registered, Self.openRefused])

        let registration = try await register()

        XCTAssertEqual(registration.account, Self.account)
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
        XCTAssertEqual(attester.keysMade, 2)
        XCTAssertEqual(registrations.requests.count, 2)
        XCTAssertTrue(signInRequests.isEmpty)
    }

    /// Every answer that means nothing was stored, on every identity version, reports the passkey.
    func testAnswersThatMeanNothingWasStoredReportThePasskey() async {
        for finish: ScriptedHTTP.Outcome in [
            .status(409, "Username is not available"),
            .answer(429, #"{"error":"rate_limited"}"#, headers: ["Retry-After": "30"]),
            .status(422, "Failed to deserialize the JSON body"),
            .status(500, "Session operation failed: redis"),
            .status(500, "Deserializing Session failed: bad"),
        ] {
            let before = reporter.unknown.count
            scriptFinish(finish)
            do {
                _ = try await register()
                XCTFail("expected a failure: \(finish)")
            } catch ArkavoError.authenticationFailed {
                // expected
            } catch {
                XCTFail("wrong error: \(error)")
            }
            XCTAssertEqual(reporter.unknown.count, before + 1, "\(finish)")
            XCTAssertTrue(signInRequests.isEmpty, "\(finish)")
            XCTAssertTrue(store.unconfirmed.isEmpty, "\(finish)")
        }
    }

    /// 401 `Account exists…` could follow a retried write that stored the passkey before identity 0.53.1:
    /// refused, but the passkey is kept.
    func testAnAccountExistsRefusalKeepsThePasskey() async {
        scriptFinish(.status(401, ArkavoClient.accountExistsText))
        do {
            _ = try await register()
            XCTFail("expected a failure")
        } catch ArkavoError.authenticationFailed {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertTrue(signInRequests.isEmpty)
    }

    func testAPasskeyWithoutAnAttestationIsReportedAndNothingIsSent() async {
        script([Self.attestChallenge, Self.attestAccepted, Self.registrationOptions])
        client.registrationProvider = { _ in
            PasskeyRegistration(credentialID: Data([0x42]), rawClientDataJSON: Data(), rawAttestationObject: nil)
        }

        do {
            _ = try await register()
            XCTFail("expected a failure")
        } catch {}
        XCTAssertEqual(reported, [Data([0x42])])
        XCTAssertEqual(http.requests.map(\.url?.path), Array(Self.ceremonyPaths.dropLast()))
    }

    // MARK: - (a) An answer that doesn't say

    func testALostAnswerIsRecoveredByASignInLimitedToTheNewPasskey() async throws {
        scriptFinish(.failure(URLError(.timedOut)), then: Self.recovered)

        let registration = try await register()

        XCTAssertEqual(registration, Registration(account: Self.account, token: nil, expiresAt: nil, handle: "alice"))
        XCTAssertEqual(http.requests.map(\.url?.path), Self.ceremonyPaths + Self.signInPaths + ["/session"])
        let start = try XCTUnwrap(http.requests[4].url)
        XCTAssertNil(URLComponents(url: start, resolvingAgainstBaseURL: false)?.queryItems, "never scoped to an account")
        XCTAssertEqual(signInRequests.count, 1)
        XCTAssertEqual(signInRequests[0].allowedCredentials.map(\.credentialID), [ScriptedRegistrations.credentialID(1)])
        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertTrue(store.unconfirmed.isEmpty)
    }

    /// Every answer that doesn't say whether the account exists is recovered the same way.
    func testAnswersThatDontSayAreRecovered() async throws {
        for finish: ScriptedHTTP.Outcome in [
            .status(200, "{}"), // no token
            .status(401, "CWT error: bad key"),
            .status(500, "Missing token"),
            .status(500, "Corrupt Session"),
            .status(500, "Database operation failed: timeout"),
            .answer(503, #"{"error":"registration_pending"}"#, headers: ["Retry-After": "10"]),
            .status(502, "<html>bad gateway</html>"),
            .status(500, #"{"error":"registered","message":"Account created; sign in"}"#),
            .failure(URLError(.networkConnectionLost)),
        ] {
            signInRequests = []
            scriptFinish(finish, then: Self.recovered)

            let registration = try await register()

            XCTAssertEqual(registration.account, Self.account, "\(finish)")
            XCTAssertEqual(signInRequests.count, 1, "\(finish)")
            XCTAssertTrue(reporter.unknown.isEmpty, "\(finish)")
        }
    }

    /// Deprecated itself so that calling the deprecated `registerUser` does not warn.
    @available(*, deprecated)
    func testRegisterUserHandsOutTheSignInTokenWhenARecoveredRegistrationHasNoSession() async throws {
        scriptFinish(.failure(URLError(.timedOut)), then: Self.recovered)

        let token = try await client.registerUser(handle: "alice", did: "did:key:z6Mktest")

        XCTAssertEqual(token, Self.signInToken)
    }

    // MARK: - (a) The 90 s window

    /// identity can still create the account up to 90 s after the finish ended: a 404 before then is
    /// not final, and the passkey is kept.
    func testA404InsideTheWindowLeavesTheRegistrationUnconfirmedAndThePasskeyKept() async {
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])
        let deadline = clock.now.addingTimeInterval(90)

        await expectUnconfirmed(retryAfter: deadline) { try await register() }

        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertEqual(store.unconfirmed, [
            UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: deadline, created: false,
                                    handle: "alice", startedAt: clock.now, app: Self.thisApp),
        ])
    }

    func testConfirmRegistrationAt89sKeepsThePasskeyAndAt91sReportsItOnce() async {
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])
        let deadline = clock.now.addingTimeInterval(90)
        await expectUnconfirmed(retryAfter: deadline) { try await register() }

        clock.now = deadline.addingTimeInterval(-1)
        script([Self.signInOptions, Self.unknownPasskey])
        await expectUnconfirmed(retryAfter: deadline) { try await client.confirmRegistration() }
        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertEqual(store.unconfirmed.count, 1)

        clock.now = deadline.addingTimeInterval(1)
        script([Self.signInOptions, Self.unknownPasskey])
        do {
            _ = try await client.confirmRegistration()
            XCTFail("expected unknownPasskey")
        } catch ArkavoError.unknownPasskey {
            // expected: the account was never created
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
        XCTAssertTrue(store.unconfirmed.isEmpty)
        XCTAssertEqual(signInRequests.map { $0.allowedCredentials.map(\.credentialID) }, Array(repeating: [ScriptedRegistrations.credentialID(1)], count: 3))
    }

    func testConfirmRegistrationEndsSignedInWhenTheAccountWasCreated() async throws {
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])
        await expectUnconfirmed(retryAfter: clock.now.addingTimeInterval(90)) { try await register() }
        script(Self.recovered)

        let registration = try await client.confirmRegistration()

        XCTAssertEqual(registration.account, Self.account)
        XCTAssertTrue(store.unconfirmed.isEmpty)
        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    func testConfirmRegistrationWithNothingUnconfirmedIsAnInvalidState() async {
        do {
            _ = try await client.confirmRegistration()
            XCTFail("expected invalidState")
        } catch ArkavoError.invalidState {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    /// An ordinary sign-in (as `connect` runs it) that picks the kept passkey inside its window reports
    /// nothing either, and nor does another client on the same keychain.
    func testAnOrdinarySignInInsideTheWindowKeepsThePasskey() async {
        let deadline = clock.now.addingTimeInterval(90)
        store.unconfirmed = [UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: deadline, created: false)]

        for signer in [client, makeTestClient()] {
            signer.credentialStore = store
            signer.credentialReporter = reporter
            signer.passkeySessions = client.passkeySessions
            signer.assertionProvider = client.assertionProvider
            script([Self.signInOptions, Self.unknownPasskey])
            signer.httpData = http.perform
            await expectUnconfirmed(retryAfter: deadline) { try await signer.passkeyCeremony(account: nil) }
        }
        XCTAssertTrue(reporter.unknown.isEmpty)

        clock.now = deadline
        script([Self.signInOptions, Self.unknownPasskey])
        do {
            _ = try await client.passkeyCeremony(account: nil)
            XCTFail("expected unknownPasskey")
        } catch ArkavoError.unknownPasskey {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
    }

    /// A passkey another registration left unconfirmed isn't touched by a sign-in with a different one.
    func testAnotherPasskeysUnknownAnswerIsFinalAtOnce() async {
        store.unconfirmed = [UnconfirmedRegistration(credentialID: Data([0x77]), notBefore: clock.now.addingTimeInterval(90), created: false)]
        script([Self.signInOptions, Self.unknownPasskey])

        do {
            _ = try await client.passkeyCeremony(account: nil)
            XCTFail("expected unknownPasskey")
        } catch ArkavoError.unknownPasskey {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
        XCTAssertEqual(store.unconfirmed.count, 1)
    }

    func testAnAssertionByAnotherPasskeyIsNeverSent() async {
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions])
        signInAnswers = [.success(Data([0x99]))]

        await expectUnconfirmed(retryAfter: clock.now.addingTimeInterval(90)) { try await register() }

        XCTAssertEqual(http.requests.map(\.url?.path), Self.ceremonyPaths + ["/authenticate"])
        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    func testACancelledRecoverySheetLeavesTheRegistrationUnconfirmed() async {
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions])
        signInAnswers = [.failure(ASAuthorizationError(.canceled))]

        await expectUnconfirmed(retryAfter: clock.now.addingTimeInterval(90)) { try await register() }

        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertEqual(store.unconfirmed.count, 1)
    }

    // MARK: - The window never ends early

    /// A keychain that loses the record: this client still holds it.
    func testALostSaveStillKeepsThePasskeyInsideTheWindow() async {
        store.unconfirmedSavesFail = true
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])
        let deadline = clock.now.addingTimeInterval(90)

        await expectUnconfirmed(retryAfter: deadline) { try await register() }
        script([Self.signInOptions, Self.unknownPasskey])
        await expectUnconfirmed(retryAfter: deadline) { try await client.confirmRegistration() }

        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertTrue(store.unconfirmed.isEmpty)
    }

    /// A keychain that can't be read: a passkey is never reported on a guess.
    func testAnUnreadableKeychainReportsNothing() async {
        store.unconfirmedUnreadable = true
        script([Self.signInOptions, Self.unknownPasskey])

        do {
            _ = try await client.passkeyCeremony(account: nil)
            XCTFail("expected unknownPasskey")
        } catch ArkavoError.unknownPasskey {
            // expected: the sign-in still fails as before
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    /// A keychain that can't be read is never written over: the windows it holds for other passkeys stay.
    func testAnUnreadableKeychainKeepsOtherPasskeysWindows() async {
        let other = UnconfirmedRegistration(credentialID: Data([0x77]), notBefore: clock.now.addingTimeInterval(60), created: false)
        store.unconfirmed = [other]
        store.unconfirmedUnreadable = true
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])

        await expectUnconfirmed(retryAfter: clock.now.addingTimeInterval(90)) { try await register() }

        store.unconfirmedUnreadable = false
        XCTAssertEqual(store.unconfirmed, [other])
        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    /// identity looked the passkey up after the finish was sent, so that is when the window is judged:
    /// sent a second before the mark and answered after it, the 404 is not final.
    func testTheWindowIsJudgedWhenTheSignInsFinishWasSent() async {
        let deadline = clock.now.addingTimeInterval(90)
        store.unconfirmed = [UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: deadline, created: false)]
        clock.now = deadline.addingTimeInterval(-1)
        script([Self.signInOptions, Self.unknownPasskey])
        let scripted = http.perform
        client.httpData = { [clock] request in
            if request.httpMethod == "POST" { clock.now = deadline.addingTimeInterval(5) }
            return try await scripted(request)
        }

        await expectUnconfirmed(retryAfter: deadline.addingTimeInterval(5)) { try await client.passkeyCeremony(account: nil) }

        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    /// The common outcome: the lost answer's account is found, and the registration ends with a session.
    func testARecoveredRegistrationOpensASessionAndHandsOutItsFirstRenewal() async throws {
        let opened = #"{"sessionId":"0f0e0d0c-0b0a-8908-8706-050403020100","credential":"1.Zmlyc3Q","sessionExpiresAt":1790086400,"idleTimeoutSeconds":3960}"#
        let renewed = #"{"token":"renewed-token","expiresAt":1790003600,"credential":"2.c2Vjb25k","sessionExpiresAt":1790086400}"#
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.signedIn, .status(201, opened), .status(200, renewed)])

        let registration = try await register()

        XCTAssertEqual(registration, Registration(
            account: Self.account, token: "renewed-token", expiresAt: Date(timeIntervalSince1970: 1_790_003_600), handle: "alice"
        ))
        XCTAssertTrue(registration.hasSession)
        XCTAssertEqual(http.requests.map(\.url?.path), Self.ceremonyPaths + Self.signInPaths + ["/session", "/session/refresh"])
        XCTAssertEqual(http.requests[6].value(forHTTPHeaderField: "X-Auth-Token"), Self.signInToken)
    }

    // MARK: - identity 0.54.0

    /// 500 `registered`: the account was created, so no 404 is ever final for its passkey.
    /// 500 `registered`: the account was created, so a 404 for its passkey is not final for a day past
    /// its window; after that it means the account is gone.
    func testARegisteredAnswerKeepsThePasskeyForADayPastItsWindow() async {
        scriptFinish(.status(500, #"{"error":"registered","message":"Account created; sign in"}"#),
                     then: [Self.signInOptions, Self.unknownPasskey])
        let deadline = clock.now.addingTimeInterval(90)
        await expectUnconfirmed(retryAfter: deadline) { try await register() }

        clock.now = deadline.addingTimeInterval(ArkavoClient.createdAccountGrace - 1)
        script([Self.signInOptions, Self.unknownPasskey])
        await expectUnconfirmed(retryAfter: clock.now) { try await client.confirmRegistration() }
        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertEqual(store.unconfirmed.first?.created, true)

        clock.now = deadline.addingTimeInterval(ArkavoClient.createdAccountGrace)
        script([Self.signInOptions, Self.unknownPasskey])
        do {
            _ = try await client.confirmRegistration()
            XCTFail("expected unknownPasskey")
        } catch ArkavoError.unknownPasskey {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
        XCTAssertTrue(store.unconfirmed.isEmpty)
    }

    /// 503 `registration_pending`: wait `Retry-After`, keep the passkey.
    func testAPendingAnswerWaitsRetryAfterAndKeepsThePasskey() async {
        let pending: ScriptedHTTP.Outcome = .answer(503, #"{"error":"registration_pending"}"#, headers: ["Retry-After": "120"])
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, pending])

        await expectUnconfirmed(retryAfter: clock.now.addingTimeInterval(120)) { try await register() }

        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertEqual(store.unconfirmed.first?.notBefore, clock.now.addingTimeInterval(120))

        // A shorter wait never brings the 90 s mark forward.
        store.unconfirmed = []
        scriptFinish(.failure(URLError(.timedOut)), then: [
            Self.signInOptions, .answer(503, #"{"error":"registration_pending"}"#, headers: ["Retry-After": "5"]),
        ])
        await expectUnconfirmed(retryAfter: clock.now.addingTimeInterval(90)) { try await register() }
    }

    // MARK: - 0.33.0: pendingRegistration() and a closed confirmation sheet

    func pending() throws -> PendingRegistration? { try client.pendingRegistration() }

    static func id(_ credentialID: Data) -> String { credentialID.base64URLEncodedString() }

    /// What `confirmRegistration()` would check, read without a sheet or a request.
    func testPendingRegistrationDescribesTheAttemptWithoutASheet() async throws {
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])
        let sentAt = clock.now
        let deadline = clock.now.addingTimeInterval(90)
        await expectUnconfirmed(retryAfter: deadline) { try await register() }
        let sheets = signInRequests.count
        let requests = http.requests.count

        XCTAssertEqual(try pending(), PendingRegistration(
            id: Self.id(ScriptedRegistrations.credentialID(1)), retryAfter: deadline, finalAfter: deadline, identityCreated: false, handle: "alice", startedAt: sentAt,
            isThisApp: true
        ))
        XCTAssertEqual(signInRequests.count, sheets)
        XCTAssertEqual(http.requests.count, requests)
    }

    func testPendingRegistrationIsNilWithNothingUnconfirmed() throws {
        XCTAssertNil(try pending())
    }

    /// An unreadable keychain is not "none": it throws, unless this client holds a record itself.
    func testAnUnreadableKeychainThrowsUnlessThisClientHoldsTheRecord() async throws {
        store.unconfirmedUnreadable = true
        XCTAssertThrowsError(try pending()) { XCTAssertEqual($0 as? PendingRegistrationUnreadable, PendingRegistrationUnreadable()) }

        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])
        await expectUnconfirmed(retryAfter: clock.now.addingTimeInterval(90)) { try await register() }
        XCTAssertEqual(try pending()?.handle, "alice")
    }

    /// `finalAfter` is exactly when `unknownPasskeyIsFinal` turns, with and without identity's `registered`.
    func testFinalAfterIsWhenAnUnknownPasskeyBecomesFinal() async throws {
        let deadline = clock.now.addingTimeInterval(90)
        for created in [false, true] {
            let record = UnconfirmedRegistration(credentialID: Data([1]), notBefore: deadline, created: created)
            let finalAfter = ArkavoClient.finalAfter(record)
            XCTAssertFalse(ArkavoClient.unknownPasskeyIsFinal(record, at: finalAfter.addingTimeInterval(-0.001)))
            XCTAssertTrue(ArkavoClient.unknownPasskeyIsFinal(record, at: finalAfter))
        }

        scriptFinish(.status(500, #"{"error":"registered","message":"Account created; sign in"}"#),
                     then: [Self.signInOptions, Self.unknownPasskey])
        await expectUnconfirmed(retryAfter: deadline) { try await register() }
        let pending = try XCTUnwrap(try pending())
        XCTAssertTrue(pending.identityCreated)
        XCTAssertEqual(pending.retryAfter, deadline)
        XCTAssertEqual(pending.finalAfter, deadline.addingTimeInterval(ArkavoClient.createdAccountGrace))
    }

    /// This app's attempt is the one described and checked, though another app's is later.
    func testThisAppsAttemptIsPreferredOverAnotherAppsLaterOne() async throws {
        let deadline = clock.now.addingTimeInterval(90)
        store.unconfirmed = [
            UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: deadline, created: false,
                                    handle: "alice", startedAt: clock.now, app: Self.thisApp),
            UnconfirmedRegistration(credentialID: Data([0x77]), notBefore: deadline.addingTimeInterval(30), created: false,
                                    handle: "bob", startedAt: clock.now, app: "com.arkavo.other"),
        ]

        XCTAssertEqual(try pending()?.handle, "alice")
        XCTAssertEqual(try pending()?.isThisApp, true)

        clock.now = deadline
        script(Self.recovered)
        _ = try await client.confirmRegistration()
        XCTAssertEqual(signInRequests.map { $0.allowedCredentials.map(\.credentialID) }, [[ScriptedRegistrations.credentialID(1)]])
        XCTAssertEqual(store.unconfirmed.map(\.credentialID), [Data([0x77])])
    }

    /// With no record of this app's, the pick is 0.32.0's: this client's latest, then the keychain's.
    func testWithoutThisAppsRecordThePickIsAsBefore() async throws {
        let deadline = clock.now.addingTimeInterval(90)
        let unmarked = UnconfirmedRegistration(credentialID: Data([0x66]), notBefore: deadline, created: false)
        let others = UnconfirmedRegistration(credentialID: Data([0x77]), notBefore: deadline, created: false,
                                             handle: "bob", startedAt: clock.now, app: "com.arkavo.other")
        store.unconfirmed = [unmarked, others]
        XCTAssertEqual(try pending(), PendingRegistration(
            id: Self.id(Data([0x77])), retryAfter: deadline, finalAfter: deadline, identityCreated: false, handle: "bob", startedAt: clock.now,
            isThisApp: false
        ))

        // A record a sign-in made here (503 `registration_pending`) carries no app, and this client's comes first.
        client.unconfirmedInMemory = [unmarked]
        XCTAssertEqual(try pending()?.handle, nil)
        XCTAssertEqual(try pending()?.isThisApp, nil)

        clock.now = deadline
        signInAnswers = [.success(Data([0x66]))]
        script(Self.recovered)
        _ = try await client.confirmRegistration()
        XCTAssertEqual(signInRequests.map { $0.allowedCredentials.map(\.credentialID) }, [[Data([0x66])]])
    }

    /// A 0.32.0 app rewrites the list without the new fields; this client's copy still has them.
    func testFieldsAnOlderAppDroppedAreKeptFromThisClientsCopy() async throws {
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])
        let sentAt = clock.now
        let deadline = clock.now.addingTimeInterval(90)
        await expectUnconfirmed(retryAfter: deadline) { try await register() }

        store.unconfirmed = [UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1),
                                                     notBefore: deadline.addingTimeInterval(30), created: false)]

        XCTAssertEqual(try pending(), PendingRegistration(
            id: Self.id(ScriptedRegistrations.credentialID(1)), retryAfter: deadline.addingTimeInterval(30), finalAfter: deadline.addingTimeInterval(30), identityCreated: false,
            handle: "alice", startedAt: sentAt, isThisApp: true
        ))

        // And the other way round: this client's copy lacks them (a sign-in made it), the keychain's has them.
        client.unconfirmedInMemory = [UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1),
                                                              notBefore: deadline, created: false)]
        store.unconfirmed = [UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: deadline,
                                                     created: false, handle: "alice", startedAt: sentAt, app: Self.thisApp)]
        XCTAssertEqual(try pending(), PendingRegistration(
            id: Self.id(ScriptedRegistrations.credentialID(1)), retryAfter: deadline, finalAfter: deadline, identityCreated: false, handle: "alice", startedAt: sentAt,
            isThisApp: true
        ))
    }

    /// The keychain list is shared with apps on 0.32.0: each version reads what the other writes.
    func testRecordsReadAndWriteAcrossVersions() throws {
        // As ArkavoKit 0.32.0 encodes a record (default JSONEncoder: base64 data, reference-date seconds).
        let old = Data(#"[{"credentialID":"AQ==","notBefore":780000000,"created":true}]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([UnconfirmedRegistration].self, from: old), [
            UnconfirmedRegistration(credentialID: Data([1]), notBefore: Date(timeIntervalSinceReferenceDate: 780_000_000), created: true),
        ])

        /// ArkavoKit 0.32.0's record type.
        struct Record032: Codable, Equatable {
            let credentialID: Data
            var notBefore: Date
            var created: Bool
        }
        let new = UnconfirmedRegistration(credentialID: Data([1]), notBefore: Date(timeIntervalSinceReferenceDate: 780_000_000),
                                          created: false, handle: "alice", startedAt: Date(timeIntervalSinceReferenceDate: 779_999_900),
                                          app: Self.thisApp)
        XCTAssertEqual(try JSONDecoder().decode([Record032].self, from: JSONEncoder().encode([new])), [
            Record032(credentialID: Data([1]), notBefore: Date(timeIntervalSinceReferenceDate: 780_000_000), created: false),
        ])

        // A record without the new fields is written exactly as 0.32.0 writes it.
        let bare = UnconfirmedRegistration(credentialID: Data([1]), notBefore: Date(timeIntervalSinceReferenceDate: 780_000_000), created: true)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(bare)) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["credentialID", "notBefore", "created"])
    }

    /// From 0.33.0 a closed confirmation sheet is passed on as it is; the registration stays unconfirmed.
    func testConfirmRegistrationPassesAClosedSheetOn() async throws {
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, Self.unknownPasskey])
        let deadline = clock.now.addingTimeInterval(90)
        await expectUnconfirmed(retryAfter: deadline) { try await register() }

        clock.now = deadline
        script([Self.signInOptions])
        signInAnswers = [.failure(ASAuthorizationError(.canceled))]
        do {
            _ = try await client.confirmRegistration()
            XCTFail("expected the sheet's error")
        } catch let error as ASAuthorizationError {
            XCTAssertEqual(error.code, .canceled)
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertTrue(reporter.unknown.isEmpty)
        XCTAssertEqual(try pending()?.retryAfter, deadline)
    }

    /// Cancelling once identity has created the account still returns it (without a session), and sends
    /// the registration once.
    func testACancelAfterTheAccountWasCreatedStillReturnsIt() async throws {
        script([Self.attestChallenge, Self.attestAccepted, Self.registrationOptions, Self.registered])
        let scripted = http.perform
        var opens = 0
        client.httpData = { request in
            if request.url?.path.hasPrefix("/session") == true {
                opens += 1
                withUnsafeCurrentTask { $0?.cancel() }
                throw URLError(.cancelled)
            }
            return try await scripted(request)
        }

        let registration = try await register()

        XCTAssertEqual(registration, Registration(account: Self.account, token: nil, expiresAt: nil, handle: "alice"))
        XCTAssertFalse(registration.hasSession)
        XCTAssertEqual(http.requests.map(\.url?.path), Self.ceremonyPaths)
        XCTAssertGreaterThan(opens, 0)
        XCTAssertNil(try pending())
    }

    // MARK: - 0.33.0: a chosen registration, the latest by start, a bounded wait

    /// Two of this app's attempts: the earlier one sits last (a sign-in's 503 moved it), yet the later
    /// start is the one described; and the earlier one can still be confirmed by name.
    func testTheLatestStartIsPickedAndAChosenOneIsConfirmed() async throws {
        let deadline = clock.now.addingTimeInterval(90)
        let alicia = UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(2), notBefore: deadline, created: false,
                                             handle: "alicia", startedAt: clock.now, app: Self.thisApp)
        let alice = UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: deadline, created: false,
                                            handle: "alice", startedAt: clock.now.addingTimeInterval(-3600), app: Self.thisApp)
        store.unconfirmed = [alicia, alice]

        XCTAssertEqual(try pending()?.handle, "alicia")

        clock.now = deadline
        script(Self.recovered)
        signInAnswers = [.success(ScriptedRegistrations.credentialID(1))]
        let chosen = PendingRegistration(id: Self.id(ScriptedRegistrations.credentialID(1)), retryAfter: deadline,
                                         finalAfter: deadline, identityCreated: false, handle: "alice",
                                         startedAt: alice.startedAt, isThisApp: true)
        let registration = try await client.confirmRegistration(chosen)

        XCTAssertEqual(registration.handle, "alice")
        XCTAssertEqual(signInRequests.map { $0.allowedCredentials.map(\.credentialID) }, [[ScriptedRegistrations.credentialID(1)]])
        XCTAssertEqual(store.unconfirmed.map(\.handle), ["alicia"])
    }

    /// A chosen registration that is no longer pending is refused with no sheet and no request.
    func testAChosenRegistrationNoLongerPendingIsAnInvalidState() async {
        let gone = PendingRegistration(id: Self.id(Data([0x55])), retryAfter: clock.now, finalAfter: clock.now,
                                       identityCreated: false, handle: "alice", startedAt: clock.now, isThisApp: true)
        do {
            _ = try await client.confirmRegistration(gone)
            XCTFail("expected invalidState")
        } catch ArkavoError.invalidState {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
        XCTAssertTrue(signInRequests.isEmpty)
        XCTAssertTrue(http.requests.isEmpty)
    }

    /// A record from a 0.32.0 app has no name; the confirmed account still has identity's.
    func testAConfirmedRecordWithoutANameGetsIdentitysName() async throws {
        let deadline = clock.now.addingTimeInterval(90)
        store.unconfirmed = [UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: deadline, created: false)]
        let pending = try XCTUnwrap(try pending())
        XCTAssertNil(pending.handle)

        clock.now = deadline
        script(Self.recovered)
        let registration = try await client.confirmRegistration(pending)
        XCTAssertEqual(registration.handle, "alice")
    }

    /// The wait an app is shown is at most five minutes, whatever the record says. From 0.35.1 so is how
    /// long a record holds the passkey: a record that says later was written under a clock that was ahead.
    func testTheReportedWaitIsAtMostFiveMinutes() async throws {
        let far = clock.now.addingTimeInterval(24 * 60 * 60)
        let cap = clock.now.addingTimeInterval(ArkavoClient.maxReportedRetryWait)
        XCTAssertEqual(ArkavoClient.maxReportedRetryWait, 300)
        store.unconfirmed = [UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: far, created: false)]

        XCTAssertEqual(try pending()?.retryAfter, cap)
        XCTAssertEqual(try pending()?.finalAfter, cap)
        XCTAssertLessThan(cap, far)
        script([Self.signInOptions, Self.unknownPasskey])
        await expectUnconfirmed(retryAfter: cap) { try await client.confirmRegistration() }
        XCTAssertTrue(reporter.unknown.isEmpty)

        // A long Retry-After is bounded for the app and, from 0.35.1, for the passkey.
        store.unconfirmed = []
        let pendingAnswer: ScriptedHTTP.Outcome = .answer(503, #"{"error":"registration_pending"}"#, headers: ["Retry-After": "3600"])
        scriptFinish(.failure(URLError(.timedOut)), then: [Self.signInOptions, pendingAnswer])
        await expectUnconfirmed(retryAfter: cap) { try await register() }
        XCTAssertEqual(store.unconfirmed.first?.notBefore, cap)
    }

    /// The "names no account" texts are the public constants, so an app can match them safely.
    func testTheNoAccountTextsAreThePublicConstants() async {
        let unnamed = TestCWT.token(sub: "not-a-uuid", cti: [9])
        script([Self.attestChallenge, Self.attestAccepted, Self.registrationOptions,
                .answer(200, "{}", headers: ["X-Auth-Token": unnamed])])
        do {
            _ = try await register()
            XCTFail("expected authenticationFailed")
        } catch let ArkavoError.authenticationFailed(text) {
            XCTAssertEqual(text, ArkavoClient.registrationTokenNamesNoAccount)
        } catch {
            XCTFail("wrong error: \(error)")
        }

        scriptFinish(.failure(URLError(.timedOut)), then: [
            Self.signInOptions, .status(200, #"{"token":"\#(unnamed)","handle":"alice"}"#),
        ])
        do {
            _ = try await register()
            XCTFail("expected authenticationFailed")
        } catch let ArkavoError.authenticationFailed(text) {
            XCTAssertEqual(text, ArkavoClient.signInTokenNamesNoAccount)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    // MARK: - 0.35.0: checkRegistration(_:) says why it couldn't tell

    /// This app's attempt, pending until 90 s from now; what `pendingRegistration()` describes.
    func pendingAttempt(created: Bool = false) throws -> PendingRegistration {
        store.unconfirmed = [UnconfirmedRegistration(
            credentialID: ScriptedRegistrations.credentialID(1), notBefore: clock.now.addingTimeInterval(90), created: created,
            handle: "alice", startedAt: clock.now, app: Self.thisApp
        )]
        return try XCTUnwrap(pending())
    }

    func check(_ attempt: PendingRegistration) async throws -> RegistrationCheck {
        try await client.checkRegistration(attempt)
    }

    func testACheckThatFindsTheAccountReturnsWhatConfirmRegistrationReturns() async throws {
        let attempt = try pendingAttempt()
        clock.now = attempt.retryAfter
        script(Self.recovered)

        let result = try await check(attempt)

        XCTAssertEqual(result, .confirmed(Registration(account: Self.account, token: nil, expiresAt: nil, handle: "alice")))
        XCTAssertEqual(http.requests.map(\.url?.path), Self.signInPaths + ["/session"])
        XCTAssertEqual(signInRequests.map { $0.allowedCredentials.map(\.credentialID) }, [[ScriptedRegistrations.credentialID(1)]])
        XCTAssertTrue(reported.isEmpty)
        XCTAssertNil(try pending())
    }

    /// `.noAccount` only once the passkey has been reported, and the registration forgotten.
    func testAFinalNoSuchAccountIsNoAccountWithThePasskeyAlreadyReported() async throws {
        let attempt = try pendingAttempt()
        clock.now = attempt.finalAfter
        script([Self.signInOptions, Self.unknownPasskey])

        let result = try await check(attempt)

        XCTAssertEqual(result, .noAccount)
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
        XCTAssertNil(try pending())
    }

    func testIdentitysPendingAnswerIsPending() async throws {
        let attempt = try pendingAttempt()
        clock.now = attempt.retryAfter
        script([Self.signInOptions, .answer(503, #"{"error":"registration_pending"}"#, headers: ["Retry-After": "60"])])

        let result = try await check(attempt)

        XCTAssertEqual(result, .inconclusive(reason: .pending, retryAfter: clock.now.addingTimeInterval(60)))
        XCTAssertTrue(reported.isEmpty)
        XCTAssertEqual(try pending()?.retryAfter, clock.now.addingTimeInterval(60))
    }

    /// A "no such account" before the registration's time, or within the day after identity said it
    /// created the account, is not final yet; nothing is reported.
    func testANoSuchAccountBeforeItsTimeIsNotFinalYet() async throws {
        let attempt = try pendingAttempt()
        script([Self.signInOptions, Self.unknownPasskey])

        let early = try await check(attempt)

        XCTAssertEqual(early, .inconclusive(reason: .notFinalYet, retryAfter: attempt.retryAfter))

        let created = try pendingAttempt(created: true)
        clock.now = created.finalAfter.addingTimeInterval(-1)
        script([Self.signInOptions, Self.unknownPasskey])

        let afterCreated = try await check(created)

        XCTAssertEqual(afterCreated, .inconclusive(reason: .notFinalYet, retryAfter: clock.now))
        XCTAssertTrue(reported.isEmpty)
        XCTAssertNotNil(try pending())
    }

    /// Records that can't be read when identity's "no such account" comes leave it undecided: nothing
    /// is reported, so it is never `.noAccount`.
    func testAnUnreadableKeychainAtTheAnswerIsNotFinalYetAndReportsNothing() async throws {
        let attempt = try pendingAttempt()
        clock.now = attempt.finalAfter
        script([Self.signInOptions, Self.unknownPasskey])
        let scripted = http.perform
        client.httpData = { [unowned self] request in
            if request.httpMethod == "POST" { store.unconfirmedUnreadable = true }
            return try await scripted(request)
        }

        let result = try await check(attempt)

        // Not now: until the records can be read, checking again can't tell more.
        XCTAssertEqual(result, .inconclusive(reason: .notFinalYet, retryAfter: clock.now.addingTimeInterval(ArkavoClient.unreadableRecordsWait)))
        XCTAssertTrue(reported.isEmpty)
        store.unconfirmedUnreadable = false
        XCTAssertNotNil(try pending())
    }

    /// No answer from identity, before the sheet or after it (a lost reply), is unreachable.
    func testNoAnswerFromIdentityIsUnreachable() async throws {
        for (label, outcomes) in [
            ("offline at the start", [ScriptedHTTP.Outcome.failure(URLError(.notConnectedToInternet))]),
            ("finish timed out", [Self.signInOptions, .failure(URLError(.timedOut))]),
            ("connection lost", [Self.signInOptions, .failure(URLError(.networkConnectionLost))]),
        ] {
            let attempt = try pendingAttempt()
            script(outcomes)

            let result = try await check(attempt)

            XCTAssertEqual(result, .inconclusive(reason: .unreachable, retryAfter: attempt.retryAfter), label)
        }
        XCTAssertTrue(reported.isEmpty)
    }

    /// Anything identity answered, and anything the kit can't classify, is identityError, never unreachable.
    func testEveryOtherAnswerIsIdentityError() async throws {
        let cases: [(String, [ScriptedHTTP.Outcome], Error?)] = [
            ("start refused", [.status(500, "Internal Server Error")], nil),
            ("unusable options", [.status(200, "{}")], nil),
            ("finish 500", [Self.signInOptions, .status(500, "Internal Server Error")], nil),
            ("503 without registration_pending", [Self.signInOptions, .answer(503, "Service Unavailable", headers: ["Retry-After": "5"])], nil),
            ("another 404", [Self.signInOptions, .status(404, "Not Found")], nil),
            ("no token", [Self.signInOptions, .status(200, #"{"handle":"alice"}"#)], nil),
            ("malformed response", [Self.signInOptions, .failure(URLError(.badServerResponse))], nil),
        ]
        for (label, outcomes, sheetError) in cases {
            let attempt = try pendingAttempt()
            script(outcomes)
            signInAnswers = sheetError.map { [.failure($0)] } ?? []

            let result = try await check(attempt)

            XCTAssertEqual(result, .inconclusive(reason: .identityError, retryAfter: attempt.retryAfter), label)
            XCTAssertNotNil(try pending(), label)
        }
        XCTAssertTrue(reported.isEmpty)
    }

    func testUnreachableMeansOnlyThatNoAnswerCame() {
        for code in ArkavoClient.noAnswerCodes {
            XCTAssertEqual(ArkavoClient.inconclusiveReason(of: URLError(code)), .unreachable, "\(code)")
        }
        for error: Error in [URLError(.badServerResponse), URLError(.cancelled), URLError(.cannotDecodeContentData),
                             ArkavoError.invalidResponse, ArkavoError.authenticationFailed("Invalid response from server"),
                             CancellationError()] {
            XCTAssertEqual(ArkavoClient.inconclusiveReason(of: error), .identityError, "\(error)")
        }
        XCTAssertEqual(ArkavoClient.inconclusiveReason(of: ASAuthorizationError(.failed)), .passkeySheetFailed)
    }

    func testACheckPassesAClosedSheetOnAndKeepsTheRegistration() async throws {
        let attempt = try pendingAttempt()
        script([Self.signInOptions])
        signInAnswers = [.failure(ASAuthorizationError(.canceled))]

        do {
            _ = try await check(attempt)
            XCTFail("expected the sheet's error")
        } catch let error as ASAuthorizationError {
            XCTAssertEqual(error.code, .canceled)
        }
        XCTAssertTrue(reported.isEmpty)
        XCTAssertEqual(try pending(), attempt)
    }

    func testCheckingARegistrationNoLongerPendingIsAnInvalidState() async throws {
        let attempt = try pendingAttempt()
        store.unconfirmed = []

        do {
            _ = try await check(attempt)
            XCTFail("expected invalidState")
        } catch ArkavoError.invalidState {
            // expected
        }
        XCTAssertTrue(signInRequests.isEmpty)
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testTheReasonsAreDistinctAndNamed() {
        let reasons: [RegistrationCheck.InconclusiveReason] = [.unreachable, .pending, .notFinalYet, .passkeySheetFailed, .identityError]
        XCTAssertEqual(Set(reasons).count, 5)
        XCTAssertEqual(reasons.map(\.description), ["unreachable", "pending", "notFinalYet", "passkeySheetFailed", "identityError"])
    }

    /// The device's own failure is never put down to identity: nothing is sent for the passkey.
    func testAFailedSheetOrAnotherPasskeyIsPasskeySheetFailed() async throws {
        for (label, answer) in [
            ("sheet failed", Result<Data, Error>.failure(ASAuthorizationError(.failed))),
            ("not handled", .failure(ASAuthorizationError(.notHandled))),
            ("another passkey", .success(ScriptedRegistrations.credentialID(2))),
        ] {
            let attempt = try pendingAttempt()
            script([Self.signInOptions])
            signInAnswers = [answer]

            let result = try await check(attempt)

            XCTAssertEqual(result, .inconclusive(reason: .passkeySheetFailed, retryAfter: attempt.retryAfter), label)
            XCTAssertEqual(http.requests.map(\.url?.path), ["/authenticate"], label)
            XCTAssertNotNil(try pending(), label)
        }
        XCTAssertTrue(reported.isEmpty)
    }

    /// A long `Retry-After`: the wait handed out, and how long the passkey is held, are at most five minutes.
    func testAnInconclusiveWaitIsCappedAtFiveMinutes() async throws {
        let attempt = try pendingAttempt()
        script([Self.signInOptions, .answer(503, #"{"error":"registration_pending"}"#, headers: ["Retry-After": "3600"])])

        let result = try await check(attempt)

        XCTAssertEqual(result, .inconclusive(reason: .pending, retryAfter: clock.now.addingTimeInterval(ArkavoClient.maxReportedRetryWait)))
        XCTAssertEqual(store.unconfirmed.first?.notBefore, clock.now.addingTimeInterval(ArkavoClient.maxStoredRetryAfter))
    }

    func testACheckThatOpensASessionReturnsItsFirstRenewal() async throws {
        let attempt = try pendingAttempt()
        let opened = #"{"sessionId":"0f0e0d0c-0b0a-8908-8706-050403020100","credential":"1.Zmlyc3Q","sessionExpiresAt":1790086400,"idleTimeoutSeconds":3960}"#
        let renewed = #"{"token":"renewed-token","expiresAt":1790003600,"credential":"2.c2Vjb25k","sessionExpiresAt":1790086400}"#
        script([Self.signInOptions, Self.signedIn, .status(201, opened), .status(200, renewed)])

        let result = try await check(attempt)

        let registration = Registration(account: Self.account, token: "renewed-token",
                                        expiresAt: Date(timeIntervalSince1970: 1_790_003_600), handle: "alice")
        XCTAssertEqual(result, .confirmed(registration))
        XCTAssertTrue(registration.hasSession)
        XCTAssertEqual(http.requests.map(\.url?.path), Self.signInPaths + ["/session", "/session/refresh"])
    }

    /// The case identity's contract rules out throws as `confirmRegistration(_:)` does: the account exists.
    func testASignInTokenNamingNoAccountThrowsAsConfirmDoes() async throws {
        let attempt = try pendingAttempt()
        let unnamed = TestCWT.token(sub: "not-a-uuid", cti: [9])
        script([Self.signInOptions, .status(200, #"{"token":"\#(unnamed)","handle":"alice"}"#)])

        do {
            _ = try await check(attempt)
            XCTFail("expected authenticationFailed")
        } catch let ArkavoError.authenticationFailed(text) {
            XCTAssertEqual(text, ArkavoClient.signInTokenNamesNoAccount)
        }
        XCTAssertTrue(reported.isEmpty)
    }

    // MARK: - 0.35.1: how long a record can hold a passkey

    func testRetryAfterIsReadAsDeltaSecondsAndHeldToFiveMinutes() {
        XCTAssertEqual(ArkavoClient.retryAfterSeconds("60"), 60)
        XCTAssertEqual(ArkavoClient.retryAfterSeconds(" 90 "), 90)
        XCTAssertEqual(ArkavoClient.retryAfterSeconds("0"), 0)
        XCTAssertEqual(ArkavoClient.retryAfterSeconds("3600"), ArkavoClient.maxStoredRetryAfter)
        XCTAssertEqual(ArkavoClient.retryAfterSeconds("99999999999999999999999"), ArkavoClient.maxStoredRetryAfter)
        for value in [nil, "", "inf", "infinity", "nan", "1e9", "-5", "+5", "5.5", "Wed, 21 Oct 2026 07:28:00 GMT"] {
            XCTAssertNil(ArkavoClient.retryAfterSeconds(value), value ?? "nil")
        }
    }

    /// A 503's long wait holds the passkey at most five minutes; one that isn't delta-seconds, 30 s.
    func testAPendingAnswersWaitIsHeldToFiveMinutes() async throws {
        for (header, held) in [("86400", ArkavoClient.maxStoredRetryAfter), ("inf", 30), ("nan", 30), ("1e9", 30)] {
            let attempt = try pendingAttempt()
            clock.now = attempt.retryAfter
            script([Self.signInOptions, .answer(503, #"{"error":"registration_pending"}"#, headers: ["Retry-After": header])])

            let result = try await check(attempt)

            XCTAssertEqual(result, .inconclusive(reason: .pending, retryAfter: clock.now.addingTimeInterval(held)), header)
            XCTAssertEqual(store.unconfirmed.first?.notBefore, clock.now.addingTimeInterval(held), header)
        }
    }

    /// A record written while the device's clock was a month ahead is brought back to five minutes
    /// from now and saved, so it runs out then: identity's "no such account" is final after that.
    func testARecordWrittenWhileTheClockWasAheadRunsOutWithinTheHold() async throws {
        let ahead = clock.now.addingTimeInterval(30 * 24 * 3600)
        store.unconfirmed = [UnconfirmedRegistration(
            credentialID: ScriptedRegistrations.credentialID(1), notBefore: ahead, created: false,
            handle: "alice", startedAt: ahead.addingTimeInterval(-90), app: Self.thisApp
        )]
        let held = clock.now.addingTimeInterval(ArkavoClient.maxRecordHold)

        let attempt = try XCTUnwrap(pending())

        XCTAssertEqual(attempt.retryAfter, held)
        XCTAssertEqual(attempt.finalAfter, held)
        XCTAssertEqual(store.unconfirmed.first?.notBefore, held)

        // Read again once that time has come: it isn't pushed out again.
        clock.now = held
        XCTAssertEqual(try pending()?.retryAfter, clock.now)
        script([Self.signInOptions, Self.unknownPasskey])

        let result = try await check(try XCTUnwrap(pending()))

        XCTAssertEqual(result, .noAccount)
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
    }

    /// The day after identity said "created" still counts from the record's own time, once brought back.
    func testACreatedRecordWrittenAheadKeepsItsDayFromTheHold() throws {
        let ahead = clock.now.addingTimeInterval(365 * 24 * 3600)
        store.unconfirmed = [UnconfirmedRegistration(credentialID: ScriptedRegistrations.credentialID(1), notBefore: ahead, created: true)]
        let held = clock.now.addingTimeInterval(ArkavoClient.maxRecordHold)

        XCTAssertEqual(try pending()?.finalAfter, held.addingTimeInterval(ArkavoClient.createdAccountGrace))
    }

    /// This client's own copy is brought back too, even when the device's records can't be read.
    func testThisClientsOwnCopyIsHeldToTheClockToo() throws {
        client.unconfirmedInMemory = [UnconfirmedRegistration(
            credentialID: ScriptedRegistrations.credentialID(1), notBefore: clock.now.addingTimeInterval(86400), created: false
        )]
        store.unconfirmedUnreadable = true

        XCTAssertEqual(try pending()?.finalAfter, clock.now.addingTimeInterval(ArkavoClient.maxRecordHold))
    }

    /// Records within the hold are left as they are.
    func testRecordsWithinTheHoldAreUnchanged() throws {
        let attempt = try pendingAttempt()
        let before = store.unconfirmed

        XCTAssertEqual(try pending(), attempt)
        XCTAssertEqual(store.unconfirmed, before)
        XCTAssertEqual(attempt.finalAfter, clock.now.addingTimeInterval(ArkavoClient.registrationCommitWindow))
    }

    // MARK: - 0.35.2: a registration's record from before its request is sent

    /// Runs `body` when the registration's `POST /register` reaches the transport, before it is answered.
    func onRegisterSent(_ body: @escaping @MainActor () -> Void) {
        let perform = http.perform
        client.httpData = { request in
            if request.httpMethod == "POST", request.url?.path == "/register" { body() }
            return try await perform(request)
        }
    }

    /// Another client, on a keychain holding only `records`.
    func otherClient(on records: [UnconfirmedRegistration]) -> (ArkavoClient, FakeCredentialStore) {
        let other = makeTestClient()
        let otherStore = FakeCredentialStore()
        otherStore.unconfirmed = records
        other.credentialStore = otherStore
        other.credentialReporter = reporter
        other.appIdentifier = Self.thisApp
        other.passkeySessions = PasskeySessions(store: InMemorySessionStore(), keys: SoftwareSessionKeys(), now: clock.read)
        other.assertionProvider = client.assertionProvider
        return (other, otherStore)
    }

    /// The keychain's records as they were when the registration's request was sent.
    func recordsAtSend() async throws -> [UnconfirmedRegistration] {
        scriptFinish(Self.registered, then: [Self.openRefused])
        var atSend: [UnconfirmedRegistration] = []
        onRegisterSent { [unowned self] in atSend = store.unconfirmed }
        _ = try await register()
        return atSend
    }

    func testARegistrationsRecordIsWrittenBeforeItsRequestIsSent() async throws {
        let sentAt = clock.now
        scriptFinish(Self.registered, then: [Self.openRefused])
        var atSend: [UnconfirmedRegistration] = []
        var offeredAtSend: Result<PendingRegistration?, Error>?
        var heldAtSend: UnconfirmedRegistration?
        onRegisterSent { [unowned self] in
            atSend = store.unconfirmed
            offeredAtSend = Result { try client.pendingRegistration() }
            heldAtSend = client.unconfirmedRegistration(ScriptedRegistrations.credentialID(1))
        }

        _ = try await register()

        XCTAssertEqual(atSend, [UnconfirmedRegistration(
            credentialID: ScriptedRegistrations.credentialID(1), notBefore: sentAt.addingTimeInterval(ArkavoClient.maxRecordHold),
            created: false, handle: "alice", startedAt: sentAt, app: Self.thisApp
        )])
        // Not offered while this client waits on it; the passkey is still kept meanwhile.
        XCTAssertNil(try XCTUnwrap(offeredAtSend).get())
        XCTAssertNotNil(heldAtSend)
        // Created: the answer settles it.
        XCTAssertTrue(store.unconfirmed.isEmpty)
        XCTAssertTrue(client.unconfirmedInMemory.isEmpty)
        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    /// The record from before the send, on its own: another client keeps the passkey through its window,
    /// offers the registration, and reports the passkey once the window is over.
    func testTheRecordFromBeforeTheSendKeepsThePasskeyThroughItsWindow() async throws {
        let sentAt = clock.now
        let (other, otherStore) = otherClient(on: try await recordsAtSend())
        let end = sentAt.addingTimeInterval(ArkavoClient.maxRecordHold)

        let pending = try XCTUnwrap(try other.pendingRegistration())
        XCTAssertEqual(pending.handle, "alice")
        XCTAssertEqual(pending.isThisApp, true)
        XCTAssertEqual(pending.finalAfter, end)

        clock.now = sentAt.addingTimeInterval(60)
        script([Self.signInOptions, Self.unknownPasskey])
        other.httpData = http.perform
        await expectUnconfirmed(retryAfter: end) { try await other.passkeyCeremony(account: nil) }
        XCTAssertTrue(reporter.unknown.isEmpty)

        clock.now = end
        script([Self.signInOptions, Self.unknownPasskey])
        other.httpData = http.perform
        do {
            _ = try await other.passkeyCeremony(account: nil)
            XCTFail("expected unknownPasskey")
        } catch ArkavoError.unknownPasskey {
            // expected
        }
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
        XCTAssertTrue(otherStore.unconfirmed.isEmpty)
    }

    func testACheckThatFindsTheAccountForgetsTheRecordFromBeforeTheSend() async throws {
        let (other, otherStore) = otherClient(on: try await recordsAtSend())
        let pending = try XCTUnwrap(try other.pendingRegistration())
        script(Self.recovered)
        other.httpData = http.perform

        let result = try await other.checkRegistration(pending)

        guard case let .confirmed(registration) = result else { return XCTFail("expected confirmed: \(result)") }
        XCTAssertEqual(registration.account, Self.account)
        XCTAssertTrue(otherStore.unconfirmed.isEmpty)
        XCTAssertTrue(reporter.unknown.isEmpty)
    }

    /// A ticket refusal forgets the record and reports the passkey; a 401 `Account exists…` keeps both,
    /// the record's window then running from the answer.
    func testEachAnswerSettlesTheRecordFromBeforeTheSend() async throws {
        script([Self.attestChallenge, Self.attestAccepted, Self.registrationOptions, .status(403, #"{"error":"ticket_expired"}"#),
                Self.attestChallenge, Self.attestAccepted, Self.registrationOptions, Self.registered, Self.openRefused])
        _ = try await register()
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
        XCTAssertTrue(store.unconfirmed.isEmpty)
        XCTAssertTrue(client.unconfirmedInMemory.isEmpty)

        clock.now = clock.now.addingTimeInterval(1000)
        let sentAt = clock.now
        scriptFinish(.status(401, ArkavoClient.accountExistsText))
        do {
            _ = try await register()
            XCTFail("expected a failure")
        } catch ArkavoError.authenticationFailed {
            // expected
        }
        XCTAssertEqual(store.unconfirmed, [UnconfirmedRegistration(
            credentialID: ScriptedRegistrations.credentialID(1), notBefore: sentAt.addingTimeInterval(ArkavoClient.registrationCommitWindow),
            created: false, handle: "alice", startedAt: sentAt, app: Self.thisApp
        )])
        XCTAssertEqual(reported, [ScriptedRegistrations.credentialID(1)])
    }

    /// While a registration waits on its answer, another one left unconfirmed is still the one offered.
    func testARegistrationInFlightDoesNotHideAnotherPendingOne() async throws {
        store.unconfirmed = [UnconfirmedRegistration(
            credentialID: Data([0x77]), notBefore: clock.now.addingTimeInterval(60), created: false,
            handle: "bob", startedAt: clock.now.addingTimeInterval(-30), app: Self.thisApp
        )]
        scriptFinish(Self.registered, then: [Self.openRefused])
        var offeredAtSend: Result<PendingRegistration?, Error>?
        onRegisterSent { [unowned self] in offeredAtSend = Result { try client.pendingRegistration() } }

        _ = try await register()

        XCTAssertEqual(try XCTUnwrap(offeredAtSend).get()?.handle, "bob")
        XCTAssertEqual(try pending()?.handle, "bob")
    }

    /// A keychain that can't keep the record doesn't stop the registration; this client holds it meanwhile.
    func testARegistrationIsSentWhenItsRecordCantBeKept() async throws {
        for unreadable in [false, true] {
            store.unconfirmedSavesFail = !unreadable
            store.unconfirmedUnreadable = unreadable
            scriptFinish(Self.registered, then: [Self.openRefused])
            var heldAtSend: UnconfirmedRegistration?
            onRegisterSent { [unowned self] in heldAtSend = client.unconfirmedRegistration(ScriptedRegistrations.credentialID(1)) }

            let registration = try await register()

            XCTAssertEqual(registration.account, Self.account, "unreadable \(unreadable)")
            XCTAssertNotNil(heldAtSend, "unreadable \(unreadable)")
            XCTAssertTrue(store.unconfirmed.isEmpty, "unreadable \(unreadable)")
            XCTAssertTrue(client.unconfirmedInMemory.isEmpty, "unreadable \(unreadable)")
        }
    }
}

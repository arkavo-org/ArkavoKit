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

    let client = makeTestClient()
    let attester = ScriptedAttester()
    let store = FakeCredentialStore()
    let reporter = RecordingReporter()
    var registrations = ScriptedRegistrations()
    var http = ScriptedHTTP([])

    override func setUp() async throws {
        client.appAttester = attester
        client.credentialStore = store
        client.credentialReporter = reporter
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

        XCTAssertEqual(registration, Registration(account: Self.account, token: nil, expiresAt: nil))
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
}

import ArkavoCatalog
import AuthenticationServices
import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import ArkavoPublishing

// Support for the tests of the pointer signing: a fixture passkey and its attestation, a fake passkey sheet that
// signs real ES256 assertions with the attested key, a verifier that mirrors the node's checks, and an
// identity-service stub.

// MARK: - Fixtures

enum CatalogSigningFixtures {
    static let credentialID = Data(0..<16)
    static let credentialIDString = "AAECAwQFBgcICQoLDA0ODw"
    static let relyingParty = "identity.arkavo.net"
    static let origin = "https://identity.arkavo.net"

    /// An attestation as the identity service makes one, signed with a fixture key (the one ArkavoCatalogTests reads).
    /// Its credential key is the P-256 scalar 0x07 x 32.
    static let attestationHex = "d2845846a3012603782a6170706c69636174696f6e2f61726b61766f2d706173736b65792d63726564656e7469616c2b63626f72045461726b61766f2d666978747572652d6b69642d31a0590100a763747970781961726b61766f2d706173736b65792d63726564656e7469616c63697373781b68747470733a2f2f6964656e746974792e61726b61766f2e6e657463737562782430613162326333642d303030302d343030302d383030302d3030303030303030303030316c63726564656e7469616c496450000102030405060708090a0b0c0d0e0f697075626c69634b6579a4010220012158201e18532fd4754c02f3041d9c75ceb33b83ffd81ac7ce4fe882ccb1c98bc5896e225820a46c311c4e2ff40dd96a3653e6e45445d32dfe486eced75c7a90c6a18881c0a36472704964736964656e746974792e61726b61766f2e6e6574636961741a68e778005840f568be35ab831986618bee8fc0b863cbb02169a3b8e870cc4a02a96982387707e21a8551a68a3f9c7349042b24bde95cba23692298a8df9760407c49d5821557"

    static let keyX = "1e18532fd4754c02f3041d9c75ceb33b83ffd81ac7ce4fe882ccb1c98bc5896e"
    static let keyY = "a46c311c4e2ff40dd96a3653e6e45445d32dfe486eced75c7a90c6a18881c0a3"

    /// The attestation as a bundle carries it: base64url of the COSE_Sign1 bytes.
    static var attestation: String { Base64URL.encode(Data(hex: attestationHex)) }

    static let passkey = try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))

    /// The 16 raw bytes of the fixture account's UUID, which is a passkey's user handle.
    static let userHandle = Data(hex: "0a1b2c3d000040008000000000000001")

    /// A real ES256 assertion by `passkey` over `challenge` (the raw 32 bytes), as the platform returns it.
    static func assertion(challenge: Data, userID: Data?) -> CatalogAssertion {
        var authenticatorData = Data(SHA256.hash(data: Data(relyingParty.utf8)))
        authenticatorData.append(0x05)  // UP | UV
        authenticatorData.append(contentsOf: [0, 0, 0, 0])
        let clientData = Data(
            #"{"type":"webauthn.get","challenge":"\#(Base64URL.encode(challenge))","origin":"\#(origin)","crossOrigin":false}"#.utf8)
        let message = authenticatorData + Data(SHA256.hash(data: clientData))
        let signature = try! passkey.signature(for: message).derRepresentation
        return CatalogAssertion(
            credentialID: credentialID, authenticatorData: authenticatorData,
            clientDataJSON: clientData, signature: signature, userID: userID)
    }

    /// The bundle a signature of `pointer` should give: an assertion over SHA-256(pointer) and the golden attestation.
    static func bundle(pointer: Data) -> CatalogBundle {
        let signed = assertion(challenge: Data(SHA256.hash(data: pointer)), userID: userHandle)
        return try! CatalogBundle(
            pointer: pointer, credentialID: signed.credentialID, authenticatorData: signed.authenticatorData,
            clientDataJSON: signed.clientDataJSON, signature: signed.signature,
            attestation: attestation(for: (try? CatalogPointer.decode(pointer))?.owner ?? TestTokens.sub))
    }

    /// The key set the fixture attestation's key is in, with a count of what it was asked. It can be told to answer
    /// nothing, or not to have the key.
    final class IdentityKeys: IdentityKeyLookup {
        enum Behavior { case listed, notListed, unavailable }
        private let state = Mutex<(behavior: Behavior, asked: Int)>((.listed, 0))

        var asked: Int { state.withLock { $0.asked } }
        func set(_ behavior: Behavior) { state.withLock { $0.behavior = behavior } }

        func key(for keyID: Data) async throws -> IdentityKey? {
            let behavior = state.withLock { state in
                state.asked += 1
                return state.behavior
            }
            switch behavior {
            case .unavailable: throw URLError(.notConnectedToInternet)
            case .notListed: return nil
            case .listed: return keyID == Self.keyID ? .es256(identityKey.publicKey) : nil
            }
        }

        static let keyID = Data("arkavo-fixture-kid-1".utf8)
    }

    /// The key the fixture attestation is signed with.
    static let identityKey = try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x42, count: 32))

    /// The fixture attestation, for another account: the same bytes with `sub` in the subject's place, signed again.
    static func attestation(for sub: String) -> Data {
        let fixture = Data(hex: attestationHex)
        guard sub != TestTokens.sub else { return fixture }
        let header = fixture[4..<74]
        let text = Data(sub.utf8)
        let textHead = text.count < 24 ? [0x60 | UInt8(text.count)] : [0x78, UInt8(text.count)]
        var claims = Data(fixture[78..<334])
        claims.replaceSubrange(claims.range(of: Data([0x78, 0x24]) + Data(TestTokens.sub.utf8))!, with: textHead + text)
        let signed = Data([0x58, 0x46]) + header
        let payload = Data([0x59, UInt8(claims.count >> 8), UInt8(claims.count & 0xFF)]) + claims
        let toSign = Data([0x84, 0x6A]) + Data("Signature1".utf8) + signed + Data([0x40]) + payload
        let signature = try! identityKey.signature(for: toSign).rawRepresentation
        return Data([0xD2, 0x84]) + signed + Data([0xA0]) + payload + Data([0x58, 0x40]) + signature
    }
}

extension Data {
    /// Test-only: `hex` must be an even-length hex string.
    init(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index ..< next], radix: 16)!)
            index = next
        }
        self.init(bytes)
    }
}

// MARK: - Fake passkey

/// Stands in for the passkey sheet. It records every prompt and signs with the golden credential key.
@MainActor final class FakePasskey {
    enum Behavior {
        case sign
        case cancel
        case fail
        case userID(Data)
    }

    var behavior: Behavior = .sign
    /// Runs while the sheet is open, before it answers: a test can hold it open there, or look around.
    var whileOpen: (@MainActor () async -> Void)?
    private(set) var prompts: [(challenge: Data, allowed: [Data])] = []

    var provider: CatalogAssertionProvider {
        { [self] challenge, allowed in
            prompts.append((challenge, allowed))
            if let whileOpen { await whileOpen() }
            switch behavior {
            case .sign:
                return CatalogSigningFixtures.assertion(challenge: challenge, userID: CatalogSigningFixtures.userHandle)
            case .cancel:
                throw ASAuthorizationError(.canceled)
            case .fail:
                throw ASAuthorizationError(.failed)
            case .userID(let handle):
                return CatalogSigningFixtures.assertion(challenge: challenge, userID: handle)
            }
        }
    }
}

// MARK: - Bundle verifier

/// Verification steps 2 to 4 of the contract, as the node runs them. For step 1 it compares the attestation with the
/// golden one and the assertion's credential id with the golden id; it does not parse COSE.
enum BundleVerifier {
    /// The node words a failure `invalid bundle: <reason>`.
    struct Rejection: Error, Equatable, CustomStringConvertible {
        let reason: String
        var description: String { reason }
    }

    /// `document` is the envelope the pointer must name.
    static func verify(_ bundle: CatalogBundle, owner: String, document: Data, hash: (Data) -> String) throws -> CatalogPointer {
        func reject(_ reason: String) -> Rejection { Rejection(reason: reason) }

        guard let pointer = try? CatalogPointer.decode(bundle.pointer) else {
            throw reject("pointer is not a valid catalog pointer")
        }
        guard pointer.owner == owner else { throw reject("pointer owner does not match the catalog subject") }

        // Step 1, reduced: the golden attestation, for the golden credential.
        guard bundle.attestation == Data(hex: CatalogSigningFixtures.attestationHex) else {
            throw reject("credential is not the attested fixture")
        }
        // The attestation names the golden subject, so the pointer's owner must be that subject.
        guard pointer.owner == TestTokens.sub else {
            throw reject("credential subject does not match the pointer owner")
        }
        guard bundle.credentialID == CatalogSigningFixtures.credentialID else {
            throw reject("assertion credentialId does not match the attested credential")
        }

        // Step 2: the assertion, against the attested key.
        let authenticatorData = bundle.authenticatorData
        let clientData = bundle.clientDataJSON
        guard let client = (try? JSONSerialization.jsonObject(with: clientData)) as? [String: Any] else {
            throw reject("clientDataJSON is not JSON")
        }
        guard client["type"] as? String == "webauthn.get" else { throw reject("clientDataJSON type must be webauthn.get") }
        guard let text = client["challenge"] as? String, !text.isEmpty, let challenge = Base64URL.decode(text) else {
            throw reject("clientDataJSON challenge missing or not base64url")
        }
        guard challenge == Data(SHA256.hash(data: bundle.pointer)) else {
            throw reject("assertion challenge is not SHA-256 of the pointer")
        }
        guard client["origin"] as? String == CatalogSigningFixtures.origin else {
            throw reject("clientDataJSON origin is not this relying party")
        }
        guard client["crossOrigin"] as? Bool != true else { throw reject("cross-origin assertions are refused") }
        guard authenticatorData.count >= 37 else { throw reject("authenticatorData too short") }
        guard authenticatorData.prefix(32) == Data(SHA256.hash(data: Data(CatalogSigningFixtures.relyingParty.utf8))) else {
            throw reject("authenticatorData rpIdHash is not this relying party")
        }
        let flags = authenticatorData[authenticatorData.startIndex + 32]
        guard flags & 0x01 != 0, flags & 0x04 != 0 else { throw reject("assertion must have user presence and verification") }
        guard let der = try? P256.Signing.ECDSASignature(derRepresentation: bundle.signature) else {
            throw reject("assertion signature is not DER ECDSA")
        }
        let message = authenticatorData + Data(SHA256.hash(data: clientData))
        guard CatalogSigningFixtures.passkey.publicKey.isValidSignature(der, for: message) else {
            throw reject("assertion signature does not verify")
        }

        // Steps 3 and 4: the pointer names this envelope.
        guard pointer.catalogHash == hash(document), pointer.catalogSize == document.count else {
            throw reject("catalogHash or catalogSize does not match the document")
        }
        return pointer
    }
}

// MARK: - Identity stub

/// A stand-in for identity.arkavo.net: the credential allow-list and the attestation route.
actor IdentityStub {
    private(set) var requests: [CatalogStub.Request] = []
    var allowCredentials: [(type: String, id: String)] = [("public-key", CatalogSigningFixtures.credentialIDString)]
    /// A plain-text 500 body, as the real route answers `User Not Found` and `User Has No Credentials`.
    var listingFailure: (Int, String)?
    var attestationResponse: (Int, Data) = (200, Data(#"{"attestation":"\#(CatalogSigningFixtures.attestation)"}"#.utf8))

    func setAllowCredentials(_ credentials: [(type: String, id: String)]) { allowCredentials = credentials }
    func setListingFailure(_ status: Int, _ body: String) { listingFailure = (status, body) }
    func setAttestation(_ status: Int, _ body: String) { attestationResponse = (status, Data(body.utf8)) }

    nonisolated var transport: PublishingTransport {
        PublishingTransport { request in
            let (status, data) = await self.handle(request)
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func handle(_ request: URLRequest) -> (Int, Data) {
        let url = request.url!
        let method = request.httpMethod ?? "GET"
        requests.append(CatalogStub.Request(
            method: method, path: url.path, url: url.absoluteString,
            headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody, cachePolicy: request.cachePolicy,
            timeoutInterval: request.timeoutInterval))
        switch (method, url.path) {
        case ("GET", "/authenticate"):
            if let (status, body) = listingFailure { return (status, Data(body.utf8)) }
            let items = allowCredentials.map { #"{"type":"\#($0.type)","id":"\#($0.id)"}"# }.joined(separator: ",")
            return (200, Data(#"{"publicKey":{"challenge":"AAAA","rpId":"identity.arkavo.net","allowCredentials":[\#(items)],"userVerification":"required"}}"#.utf8))
        case ("POST", "/passkeys/credential-attestation"):
            return attestationResponse
        default:
            return (404, Data(#"{"error":"no route"}"#.utf8))
        }
    }
}

// MARK: - Self-checks

/// Checks the fixtures against each other, so the catalog tests can trust them.
final class CatalogSigningFixturesTests: XCTestCase {
    private static let issuedAt = Date(timeIntervalSince1970: 1_792_371_723)
    /// Stands in for an envelope: the stub never opens one.
    private let document = Data("an envelope's bytes".utf8)

    private func pointer(seq: UInt64 = 7, owner: String = TestTokens.sub, document: Data? = nil) throws -> CatalogPointer {
        let document = document ?? self.document
        let indexHash = try ArkavoCatalog.CreatorCatalog(owner: owner).canonicalIndexHash()
        return try CatalogPointer(owner: owner, seq: seq, catalogHash: CatalogStub.hash(document),
                                  catalogSize: document.count, indexHash: indexHash, issuedAt: Self.issuedAt)
    }

    private func verify(_ bundle: CatalogBundle) throws -> CatalogPointer {
        try BundleVerifier.verify(bundle, owner: TestTokens.sub, document: document, hash: CatalogStub.hash)
    }

    private func reason(_ bundle: CatalogBundle, owner: String = TestTokens.sub) -> String? {
        do {
            _ = try BundleVerifier.verify(bundle, owner: owner, document: document, hash: CatalogStub.hash)
            return nil
        } catch let rejection as BundleVerifier.Rejection { return rejection.reason } catch { return "\(error)" }
    }

    func testGoldenPasskeyKeyIsTheAttestedKey() throws {
        XCTAssertEqual(Data(hex: CatalogSigningFixtures.attestationHex).count, 400)
        XCTAssertEqual(
            CatalogSigningFixtures.passkey.publicKey.x963Representation,
            Data(hex: "04" + CatalogSigningFixtures.keyX + CatalogSigningFixtures.keyY))

        let attestation = Data(hex: CatalogSigningFixtures.attestationHex)
        XCTAssertEqual(attestation.first, 0xD2)
        XCTAssertNotNil(attestation.range(of: CatalogSigningFixtures.credentialID))
        XCTAssertNotNil(attestation.range(of: Data(TestTokens.sub.utf8)))
        XCTAssertNotNil(attestation.range(of: Data(hex: CatalogSigningFixtures.keyX)))
        XCTAssertNotNil(attestation.range(of: Data(hex: CatalogSigningFixtures.keyY)))
        XCTAssertEqual(Base64URL.encode(CatalogSigningFixtures.credentialID), CatalogSigningFixtures.credentialIDString)
        XCTAssertEqual(Base64URL.decode(CatalogSigningFixtures.attestation), attestation)
        XCTAssertEqual(CatalogSigningFixtures.userHandle, Data(hex: TestTokens.sub.replacingOccurrences(of: "-", with: "")))
    }

    func testFakeBundleVerifiesAndTamperingFails() throws {
        let signed = try pointer()
        let bundle = CatalogSigningFixtures.bundle(pointer: signed.bytes)
        XCTAssertEqual(try verify(bundle), signed)

        func variant(pointer: Data? = nil, authenticatorData: Data? = nil, clientData: Data? = nil, signature: Data? = nil,
                     credentialID: Data? = nil, attestation: Data? = nil) throws -> CatalogBundle {
            try CatalogBundle(
                pointer: pointer ?? bundle.pointer, credentialID: credentialID ?? bundle.credentialID,
                authenticatorData: authenticatorData ?? bundle.authenticatorData,
                clientDataJSON: clientData ?? bundle.clientDataJSON, signature: signature ?? bundle.signature,
                attestation: attestation ?? bundle.attestation)
        }

        // The pointer swapped for seq + 1, keeping the assertion.
        XCTAssertEqual(reason(try variant(pointer: try pointer(seq: 8).bytes)), "assertion challenge is not SHA-256 of the pointer")

        // Another envelope, and a pointer that names another size.
        XCTAssertThrowsError(try BundleVerifier.verify(
            bundle, owner: TestTokens.sub, document: Data("other".utf8), hash: CatalogStub.hash)) {
            XCTAssertEqual(($0 as? BundleVerifier.Rejection)?.reason, "catalogHash or catalogSize does not match the document")
        }
        let wrongSize = try XCTUnwrap(String(data: signed.bytes, encoding: .utf8))
            .replacingOccurrences(of: "\"catalogSize\":\(document.count)", with: "\"catalogSize\":\(document.count + 1)")
        XCTAssertEqual(
            reason(CatalogSigningFixtures.bundle(pointer: Data(wrongSize.utf8))),
            "catalogHash or catalogSize does not match the document")
        // Another subject.
        XCTAssertEqual(reason(bundle, owner: "someone-else"), "pointer owner does not match the catalog subject")

        // The attestation names the golden subject: a properly signed pointer for another owner is refused.
        let foreign = try pointer(owner: "someone-else")
        let signedForeign = CatalogSigningFixtures.bundle(pointer: foreign.bytes)
        XCTAssertEqual(
            reason(try CatalogBundle(
                pointer: foreign.bytes, credentialID: signedForeign.credentialID,
                authenticatorData: signedForeign.authenticatorData, clientDataJSON: signedForeign.clientDataJSON,
                signature: signedForeign.signature, attestation: bundle.attestation), owner: "someone-else"),
            "credential subject does not match the pointer owner")

        let challenge = Data(SHA256.hash(data: signed.bytes))
        func clientEdit(_ old: String, _ new: String) -> Data {
            let text = String(decoding: CatalogSigningFixtures.assertion(challenge: challenge, userID: nil).clientDataJSON, as: UTF8.self)
            XCTAssertTrue(text.contains(old), "the fixture clientDataJSON has no \(old)")
            return Data(text.replacingOccurrences(of: old, with: new).utf8)
        }
        let base = CatalogSigningFixtures.assertion(challenge: challenge, userID: nil)
        var noUV = base.authenticatorData
        noUV[32] = 0x01
        XCTAssertEqual(reason(try variant(authenticatorData: noUV)), "assertion must have user presence and verification")
        var noUP = base.authenticatorData
        noUP[32] = 0x04
        XCTAssertEqual(reason(try variant(authenticatorData: noUP)), "assertion must have user presence and verification")

        let evil = String(decoding: base.clientDataJSON, as: UTF8.self)
            .replacingOccurrences(of: "https://identity.arkavo.net", with: "https://evil.example")
        XCTAssertEqual(reason(try variant(clientData: Data(evil.utf8))), "clientDataJSON origin is not this relying party")
        XCTAssertEqual(
            reason(try variant(clientData: clientEdit(#""type":"webauthn.get""#, #""type":"webauthn.create""#))),
            "clientDataJSON type must be webauthn.get")
        XCTAssertEqual(
            reason(try variant(clientData: clientEdit(#""crossOrigin":false"#, #""crossOrigin":true"#))),
            "cross-origin assertions are refused")
        XCTAssertEqual(
            reason(try variant(clientData: clientEdit(Base64URL.encode(challenge), Base64URL.encode(challenge) + "="))),
            "clientDataJSON challenge missing or not base64url")
        XCTAssertEqual(reason(try variant(clientData: Data("not json".utf8))), "clientDataJSON is not JSON")
        var wrongRP = base.authenticatorData
        wrongRP[0] ^= 0xFF
        XCTAssertEqual(reason(try variant(authenticatorData: wrongRP)), "authenticatorData rpIdHash is not this relying party")
        XCTAssertEqual(
            reason(try variant(authenticatorData: base.authenticatorData.prefix(36))), "authenticatorData too short")
        XCTAssertEqual(
            reason(try variant(signature: try CatalogSigningFixtures.passkey.signature(for: Data("x".utf8)).rawRepresentation)),
            "assertion signature is not DER ECDSA")
        XCTAssertEqual(
            reason(try variant(credentialID: Data(1..<17))), "assertion credentialId does not match the attested credential")
        XCTAssertEqual(reason(try variant(attestation: Data([0, 0, 0]))), "credential is not the attested fixture")

        // A valid structure with a signature from another key does not verify.
        let other = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32))
        let message = base.authenticatorData + Data(SHA256.hash(data: base.clientDataJSON))
        let forged = try variant(authenticatorData: base.authenticatorData, clientData: base.clientDataJSON,
                                 signature: try other.signature(for: message).derRepresentation)
        XCTAssertEqual(reason(forged), "assertion signature does not verify")
    }

    private func call(_ stub: CatalogStub, _ method: String, _ path: String, body: Data? = nil,
                      headers: [String: String] = [:]) async throws -> (Int, Data) {
        var request = URLRequest(url: URL(string: "https://node.example\(path)")!)
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await stub.transport(request)
        return (response.statusCode, data)
    }

    /// A `PUT /v2` body as `CatalogPublishRequest` builds it, with an empty catalog of the sub as its index.
    private func putBody(_ pointer: CatalogPointer, document: Data, tamper: Bool = false) throws -> Data {
        var bundle = CatalogSigningFixtures.bundle(pointer: pointer.bytes)
        if tamper {
            bundle = try CatalogBundle(
                pointer: bundle.pointer, credentialID: bundle.credentialID, authenticatorData: bundle.authenticatorData,
                clientDataJSON: bundle.clientDataJSON, signature: bundle.signature, attestation: Data([0, 0, 0]))
        }
        guard pointer.catalogHash == CatalogStub.hash(document), pointer.catalogSize == document.count else {
            // `CatalogPublishRequest` refuses a pointer that doesn't name the document, so build that body by hand.
            return Data(#"{"bundle":"#.utf8) + bundle.encoded() + Data(#","document":"\#(Base64URL.encode(document))","index":[]}"#.utf8)
        }
        return try CatalogPublishRequest.body(
            envelope: document, bundle: bundle, catalog: ArkavoCatalog.CreatorCatalog(owner: pointer.owner),
            blake3: CatalogStub.hash)
    }

    private func message(_ data: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
    }

    func testStubV2RoutesFollowTheNode() async throws {
        let sub = TestTokens.sub
        let stub = CatalogStub(sub: sub)
        let path = "/v2/catalogs/\(sub)"
        var (status, data) = try await call(stub, "GET", path)
        XCTAssertEqual(status, 404)
        XCTAssertEqual(message(data), "catalog not found")

        let first = try pointer(seq: 1)
        (status, _) = try await call(stub, "PUT", path, body: putBody(first, document: document))
        XCTAssertEqual(status, 200)
        (status, data) = try await call(stub, "GET", path)
        XCTAssertEqual(status, 200)
        XCTAssertEqual(try CatalogBundle.decode(data).pointer, first.bytes)
        let (documentStatus, stored) = try await call(stub, "GET", "/catalog-documents/\(first.catalogHash)")
        XCTAssertEqual(documentStatus, 200)
        XCTAssertEqual(stored, document)
        let pointerAfterPut = await stub.v2Pointer
        XCTAssertEqual(pointerAfterPut, first)
        let index = await stub.lastIndex
        XCTAssertEqual(index, Data("[]".utf8))

        // A seq that is not greater than the stored one.
        (status, data) = try await call(stub, "PUT", path, body: putBody(first, document: document))
        XCTAssertEqual(status, 409)
        XCTAssertEqual(message(data), "seq must be greater than 1")

        // A bundle the verifier refuses, and an envelope the pointer does not name.
        (status, data) = try await call(stub, "PUT", path, body: putBody(try pointer(seq: 2), document: document, tamper: true))
        XCTAssertEqual(status, 422)
        XCTAssertTrue(try XCTUnwrap(message(data)).hasPrefix("invalid bundle: "))
        (status, data) = try await call(stub, "PUT", path, body: putBody(try pointer(seq: 2), document: Data(document + [0x20])))
        XCTAssertEqual(message(data), "invalid bundle: catalogHash or catalogSize does not match the document")
        // A body without its index.
        (status, data) = try await call(stub, "PUT", path, body: Data(#"{"bundle":{},"document":"AA"}"#.utf8))
        XCTAssertEqual(status, 400)

        // Preconditions: checked before the seq, against the stored pointer's `"<seq>"`.
        let stale = "catalog changed since it was read"
        for headers in [["If-Match": #""0""#], ["If-Match": #"W/"1""#], ["If-None-Match": "*"]] {
            (status, data) = try await call(stub, "PUT", path, body: putBody(try pointer(seq: 2), document: document),
                                            headers: headers)
            XCTAssertEqual(status, 412, "\(headers)")
            XCTAssertEqual(message(data), stale)
        }
        (status, data) = try await call(stub, "PUT", path, body: putBody(first, document: document),
                                        headers: ["If-Match": #""1""#])
        XCTAssertEqual(message(data), "seq must be greater than 1")
        await stub.moveBaseBeforeNextV2Put(seq: 2, envelope: document)
        (status, data) = try await call(stub, "PUT", path, body: putBody(try pointer(seq: 3), document: document),
                                        headers: ["If-Match": #""1""#])
        XCTAssertEqual(status, 412)
        XCTAssertEqual(message(data), stale)
        let moved = await stub.v2Pointer?.seq
        XCTAssertEqual(moved, 2)
        (status, _) = try await call(stub, "PUT", path, body: putBody(try pointer(seq: 3), document: document),
                                     headers: ["If-Match": #""2""#])
        XCTAssertEqual(status, 200)

        // Injected failures and the lost race.
        await stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        (status, _) = try await call(stub, "PUT", path, body: putBody(try pointer(seq: 2), document: document))
        XCTAssertEqual(status, 503)
        await stub.raceNextV2Put(seq: 5, envelope: document)
        (status, data) = try await call(stub, "PUT", path, body: putBody(try pointer(seq: 2), document: document))
        XCTAssertEqual(status, 409)
        XCTAssertEqual(message(data), "seq must be greater than the stored seq: another publish won")
        let afterRace = await stub.v2Pointer?.seq
        XCTAssertEqual(afterRace, 5)
    }

    @MainActor func testFakePasskeyAndIdentityStubBehave() async throws {
        let passkey = FakePasskey()
        let challenge = Data(repeating: 3, count: 32)
        let signed = try await passkey.provider(challenge, [CatalogSigningFixtures.credentialID])
        XCTAssertEqual(signed.userID, CatalogSigningFixtures.userHandle)
        XCTAssertEqual(passkey.prompts.map(\.challenge), [challenge])
        passkey.behavior = .userID(Data([1]))
        let other = try await passkey.provider(challenge, [])
        XCTAssertEqual(other.userID, Data([1]))
        passkey.behavior = .cancel
        do { _ = try await passkey.provider(challenge, []); XCTFail("expected a throw") }
        catch let error as ASAuthorizationError { XCTAssertEqual(error.code, .canceled) }
        passkey.behavior = .fail
        do { _ = try await passkey.provider(challenge, []); XCTFail("expected a throw") }
        catch let error as ASAuthorizationError { XCTAssertEqual(error.code, .failed) }

        let identity = IdentityStub()
        let listing = try await identity.transport(URLRequest(url: URL(string: "https://identity.arkavo.net/authenticate?account=\(TestTokens.sub)")!))
        XCTAssertEqual(listing.1.statusCode, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: listing.0) as? [String: Any])
        let allow = try XCTUnwrap((json["publicKey"] as? [String: Any])?["allowCredentials"] as? [[String: String]])
        XCTAssertEqual(allow, [["type": "public-key", "id": CatalogSigningFixtures.credentialIDString]])
        var post = URLRequest(url: URL(string: "https://identity.arkavo.net/passkeys/credential-attestation")!)
        post.httpMethod = "POST"
        let attested = try await identity.transport(post)
        XCTAssertEqual(
            (try JSONSerialization.jsonObject(with: attested.0) as? [String: String])?["attestation"], CatalogSigningFixtures.attestation)
        await identity.setListingFailure(500, "User Not Found")
        let failed = try await identity.transport(URLRequest(url: URL(string: "https://identity.arkavo.net/authenticate?account=x")!))
        XCTAssertEqual(failed.1.statusCode, 500)
        XCTAssertEqual(String(decoding: failed.0, as: UTF8.self), "User Not Found")
        let identityRequests = await identity.requests
        XCTAssertEqual(identityRequests.map(\.line), ["GET /authenticate", "POST /passkeys/credential-attestation", "GET /authenticate"])
    }
}

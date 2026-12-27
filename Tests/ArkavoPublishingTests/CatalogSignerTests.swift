import ArkavoCatalog
import AuthenticationServices
import CryptoKit
import XCTest
@testable import ArkavoPublishing

/// Signing a catalog pointer with the account's passkey and attaching the identity service's attestation.
@MainActor
final class CatalogSignerTests: XCTestCase {
    private let sub = TestTokens.sub
    private let token = TestTokens.token(sub: TestTokens.sub, exp: 4_000_000_000)
    private let pointer = Data(#"{"schema":"arkavo.catalog-pointer/2","owner":"0a1b2c3d-0000-4000-8000-000000000001","seq":3}"#.utf8)

    private struct Harness {
        let signer: CatalogSigner
        let identity: IdentityStub
        let fake: FakePasskey
    }

    private func harness(transport: PublishingTransport? = nil) -> Harness {
        let identity = IdentityStub()
        let fake = FakePasskey()
        let signer = CatalogSigner(
            identityURL: TestServices.identity, transport: transport ?? identity.transport,
            assertion: fake.provider)
        return Harness(signer: signer, identity: identity, fake: fake)
    }

    /// Counts `onAssertion` calls. A reference type, so the closure captures no mutable local.
    private final class Recorder: @unchecked Sendable {
        var count = 0
        /// Built outside the main actor, so the closure is not tied to the test's isolation.
        func hook() -> () -> Void { { self.count += 1 } }
    }

    private func sign(_ h: Harness, recorder: Recorder = Recorder()) async throws -> CatalogBundle {
        try await h.signer.sign(pointer: pointer, sub: sub, token: { [token] in token }, onAssertion: recorder.hook())
    }

    private func expect(_ expected: CatalogTagError, _ h: Harness, file: StaticString = #filePath, line: UInt = #line,
                        recorder: Recorder = Recorder()) async {
        do {
            _ = try await sign(h, recorder: recorder)
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CatalogTagError, expected, file: file, line: line)
        }
    }

    func testAssertionRequestRequiresUserVerificationOverTheChallenge() {
        let challenge = Data(repeating: 0x42, count: 32)
        let request = CatalogSigner.assertionRequest(
            relyingPartyID: "identity.example", challenge: challenge,
            allowedCredentialIDs: [CatalogSigningFixtures.credentialID])
        XCTAssertEqual(request.relyingPartyIdentifier, "identity.example")
        XCTAssertEqual(request.challenge, challenge)
        XCTAssertEqual(request.userVerificationPreference, .required)
        XCTAssertEqual(request.allowedCredentials.map(\.credentialID), [CatalogSigningFixtures.credentialID])

        XCTAssertEqual(CatalogSigner.challenge(for: pointer), Data(SHA256.hash(data: pointer)))
        XCTAssertEqual(CatalogSigner.challenge(for: pointer).count, 32)
        XCTAssertEqual(CatalogSigner.userHandle(sub: sub), Data(hex: "0a1b2c3d000040008000000000000001"))
        XCTAssertNil(CatalogSigner.userHandle(sub: "arkavo:me"))
    }

    func testSignListsTheAccountsPasskeysAndSignsThePointer() async throws {
        let h = harness()
        await h.identity.setAllowCredentials(
            [("public-key", CatalogSigningFixtures.credentialIDString), ("other", "zz")])
        let recorder = Recorder()
        let bundle = try await sign(h, recorder: recorder)

        let requests = await h.identity.requests
        XCTAssertEqual(requests.map(\.line), ["GET /authenticate", "POST /passkeys/credential-attestation"])
        XCTAssertEqual(requests[0].url, "https://identity.arkavo.net/authenticate?account=0a1b2c3d-0000-4000-8000-000000000001")
        XCTAssertNil(requests[0].headers["X-Auth-Token"])
        XCTAssertNil(requests[0].headers["Authorization"])
        XCTAssertEqual(recorder.count, 1)

        XCTAssertEqual(h.fake.prompts.count, 1)
        XCTAssertEqual(h.fake.prompts[0].challenge, Data(SHA256.hash(data: pointer)))
        XCTAssertEqual(h.fake.prompts[0].allowed, [CatalogSigningFixtures.credentialID])

        let signed = CatalogSigningFixtures.assertion(challenge: Data(SHA256.hash(data: pointer)), userID: nil)
        XCTAssertEqual(bundle.pointer, pointer)
        XCTAssertEqual(bundle.credentialID, signed.credentialID)
        XCTAssertEqual(bundle.authenticatorData, signed.authenticatorData)
        XCTAssertEqual(bundle.clientDataJSON, signed.clientDataJSON)
        // ECDSA signatures are randomised, so compare by verifying rather than by bytes.
        let der = try P256.Signing.ECDSASignature(derRepresentation: bundle.signature)
        XCTAssertTrue(CatalogSigningFixtures.passkey.publicKey.isValidSignature(
            der, for: signed.authenticatorData + Data(SHA256.hash(data: signed.clientDataJSON))))
        XCTAssertEqual(bundle.attestation, Data(hex: CatalogSigningFixtures.attestationHex))
        // On the wire, every value is base64url.
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bundle.encoded()) as? [String: Any])
        XCTAssertEqual(wire["pointer"] as? String, Base64URL.encode(pointer))
        XCTAssertEqual(wire["credential"] as? String, CatalogSigningFixtures.attestation)
        XCTAssertEqual((wire["assertion"] as? [String: Any])?["credentialId"] as? String, CatalogSigningFixtures.credentialIDString)
    }

    func testSignedBundleIsAcceptedByTheNodeVerifier() async throws {
        let envelope = Data("an envelope's bytes".utf8)
        let signedPointer = try CatalogPointer(
            owner: sub, seq: 4, catalogHash: CatalogStub.hash(envelope), catalogSize: envelope.count,
            indexHash: try ArkavoCatalog.CreatorCatalog(owner: sub).canonicalIndexHash(),
            issuedAt: Date(timeIntervalSince1970: 1_792_371_723))
        let h = harness()
        let bundle = try await h.signer.sign(pointer: signedPointer.bytes, sub: sub, token: { [token] in token })
        XCTAssertEqual(
            try BundleVerifier.verify(bundle, owner: sub, document: envelope, hash: CatalogStub.hash), signedPointer)
    }

    func testAnotherAccountsPasskeyIsRefusedBeforeAttestation() async throws {
        let h = harness()
        let other = try XCTUnwrap(CatalogSigner.userHandle(sub: "0b2c3d4e-0000-4000-8000-000000000009"))
        h.fake.behavior = .userID(other)
        let recorder = Recorder()
        await expect(.wrongPasskey, h, recorder: recorder)
        XCTAssertEqual(recorder.count, 0)
        let lines = await h.identity.requests.map(\.line)
        XCTAssertEqual(lines, ["GET /authenticate"])

        // An empty handle passes (the platform omits it for some credentials).
        h.fake.behavior = .userID(Data())
        let emptyRecorder = Recorder()
        _ = try await sign(h, recorder: emptyRecorder)
        XCTAssertEqual(emptyRecorder.count, 1)
    }

    func testCancelledOrFailedSheetSignsNothing() async {
        for (behavior, expected) in [(FakePasskey.Behavior.cancel, CatalogTagError.signingCancelled),
                                     (.fail, .signingFailed)] {
            let h = harness()
            h.fake.behavior = behavior
            let recorder = Recorder()
            await expect(expected, h, recorder: recorder)
            XCTAssertEqual(recorder.count, 0)
            let lines = await h.identity.requests.map(\.line)
            XCTAssertEqual(lines, ["GET /authenticate"])
        }

        // A CatalogTagError thrown by the provider passes through unchanged.
        let identity = IdentityStub()
        let signer = CatalogSigner(
            identityURL: TestServices.identity, transport: identity.transport,
            assertion: { _, _ in throw CatalogTagError.tokenExpired })
        do {
            _ = try await signer.sign(pointer: pointer, sub: sub, token: { [token] in token })
            XCTFail("expected tokenExpired")
        } catch {
            XCTAssertEqual(error as? CatalogTagError, .tokenExpired)
        }
    }

    func testAllowListEntriesThatDecodeToNothingAreDropped() async throws {
        // An empty `id` and a non-canonical one are dropped; the real credential is the only one offered.
        let h = harness()
        await h.identity.setAllowCredentials([
            ("public-key", ""), ("public-key", "AB"), ("public-key", CatalogSigningFixtures.credentialIDString),
        ])
        _ = try await sign(h)
        XCTAssertEqual(h.fake.prompts.map(\.allowed), [[CatalogSigningFixtures.credentialID]])

        // A list with nothing left after the drops signs nothing and shows no prompt.
        let empty = harness()
        await empty.identity.setAllowCredentials([("public-key", ""), ("public-key", "AB")])
        await expect(.signingFailed, empty)
        XCTAssertTrue(empty.fake.prompts.isEmpty)
    }

    private nonisolated static func altered(
        _ a: CatalogAssertion, credentialID: Data? = nil, authenticatorData: Data? = nil, clientDataJSON: Data? = nil,
        signature: Data? = nil
    ) -> CatalogAssertion {
        CatalogAssertion(
            credentialID: credentialID ?? a.credentialID, authenticatorData: authenticatorData ?? a.authenticatorData,
            clientDataJSON: clientDataJSON ?? a.clientDataJSON, signature: signature ?? a.signature, userID: a.userID)
    }

    func testAnAssertionOutsideTheBundleSizesIsSigningFailed() async throws {
        func with(_ change: @escaping @Sendable (CatalogAssertion) -> CatalogAssertion) -> CatalogAssertionProvider {
            { challenge, _ in
                change(CatalogSigningFixtures.assertion(challenge: challenge, userID: CatalogSigningFixtures.userHandle))
            }
        }
        // Each is one byte over, or empty: the bounds of `CatalogBundle`.
        let cases: [(String, CatalogAssertionProvider)] = [
            ("empty signature", with { Self.altered($0, signature: Data()) }),
            ("81-byte signature", with { Self.altered($0, signature: Data(count: 81)) }),
            ("empty authenticator data", with { Self.altered($0, authenticatorData: Data()) }),
            ("4097-byte authenticator data", with { Self.altered($0, authenticatorData: Data(count: 4097)) }),
            ("empty client data", with { Self.altered($0, clientDataJSON: Data()) }),
            ("4097-byte client data", with { Self.altered($0, clientDataJSON: Data(count: 4097)) }),
            ("empty credential id", with { Self.altered($0, credentialID: Data()) }),
            ("1024-byte credential id", with { Self.altered($0, credentialID: Data(count: 1024)) }),
        ]
        for (name, provider) in cases {
            let identity = IdentityStub()
            let signer = CatalogSigner(
                identityURL: TestServices.identity, transport: identity.transport, assertion: provider)
            let recorder = Recorder()
            do {
                _ = try await signer.sign(pointer: pointer, sub: sub, token: { [token] in token }, onAssertion: recorder.hook())
                XCTFail("expected signingFailed: \(name)")
            } catch {
                XCTAssertEqual(error as? CatalogTagError, .signingFailed, name)
            }
            // The seq was recorded when the assertion came back, so it stays used.
            XCTAssertEqual(recorder.count, 1, name)
        }

        // A pointer outside the bundle's 1 to 1024 bytes.
        let h = harness()
        for size in [0, 1025] {
            do {
                _ = try await h.signer.sign(pointer: Data(count: size), sub: sub, token: { [token] in token })
                XCTFail("expected signingFailed: pointer of \(size) bytes")
            } catch {
                XCTAssertEqual(error as? CatalogTagError, .signingFailed, "pointer of \(size) bytes")
            }
        }

        // The edges themselves are accepted.
        let edge = CatalogSigner(
            identityURL: TestServices.identity, transport: IdentityStub().transport,
            assertion: with { Self.altered($0, signature: Data(count: 80)) })
        let bundle = try await edge.sign(pointer: Data(count: 1024), sub: sub, token: { [token] in token })
        XCTAssertEqual(bundle.signature.count, 80)
        XCTAssertEqual(bundle.pointer.count, 1024)
    }

    func testListingFailuresNeedNoPrompt() async {
        struct Down: Error {}
        let cases: [(String, (IdentityStub) async -> Void, CatalogTagError)] = [
            ("empty list", { await $0.setAllowCredentials([]) }, .signingFailed),
            ("only other types", { await $0.setAllowCredentials([("other", "zz")]) }, .signingFailed),
            ("no credentials", { await $0.setListingFailure(500, "User Has No Credentials") }, .signingFailed),
            ("user not found", { await $0.setListingFailure(500, "User Not Found") }, .notAuthenticated),
            ("503", { await $0.setListingFailure(503, "Service Unavailable") }, .identityUnavailable),
            ("other 500", { await $0.setListingFailure(500, "boom") }, .identityUnavailable),
            // The route takes no token: any other status is the identity service's fault, never the node's.
            ("401", { await $0.setListingFailure(401, #"{"error":"unauthorized"}"#) }, .identityUnavailable),
            ("403", { await $0.setListingFailure(403, "Forbidden") }, .identityUnavailable),
            ("404", { await $0.setListingFailure(404, #"{"error":"no route"}"#) }, .identityUnavailable),
            ("429", { await $0.setListingFailure(429, "slow down") }, .identityUnavailable),
            ("unreadable 200", { await $0.setListingFailure(200, "not json") }, .identityUnavailable),
            ("200 without an allow-list", { await $0.setListingFailure(200, #"{"publicKey":{}}"#) }, .identityUnavailable),
        ]
        for (name, configure, expected) in cases {
            let h = harness()
            await configure(h.identity)
            await expect(expected, h)
            XCTAssertTrue(h.fake.prompts.isEmpty, name)
            let lines = await h.identity.requests.map(\.line)
            XCTAssertEqual(lines, ["GET /authenticate"], name)
        }

        // A thrown transport error.
        let down = harness(transport: PublishingTransport { _ in throw Down() })
        await expect(.identityUnavailable, down)
        XCTAssertTrue(down.fake.prompts.isEmpty)

        // A sub that is not a UUID: nothing is requested.
        let h = harness()
        do {
            _ = try await h.signer.sign(pointer: pointer, sub: "arkavo:me", token: { [token] in token })
            XCTFail("expected signingFailed")
        } catch {
            XCTAssertEqual(error as? CatalogTagError, .signingFailed)
        }
        let requests = await h.identity.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(h.fake.prompts.isEmpty)
    }

    func testEverySignatureAsksForItsOwnAttestationWithThePasskeyToken() async throws {
        let h = harness()
        let first = try await sign(h)
        let requests = await h.identity.requests
        let post = try XCTUnwrap(requests.last)
        XCTAssertEqual(post.line, "POST /passkeys/credential-attestation")
        XCTAssertEqual(post.url, "https://identity.arkavo.net/passkeys/credential-attestation")
        XCTAssertEqual(post.headers["X-Auth-Token"], token)
        XCTAssertNil(post.headers["Authorization"])
        XCTAssertEqual(post.headers["Content-Type"], "application/json")
        XCTAssertEqual(post.body, Data(#"{"credentialId":"AAECAwQFBgcICQoLDA0ODw"}"#.utf8))
        XCTAssertEqual(first.attestation, Data(hex: CatalogSigningFixtures.attestationHex))

        // The second signature asks again, for the same credential, and carries the second answer.
        let later = Base64URL.encode(Data(repeating: 7, count: 300))
        await h.identity.setAttestation(200, #"{"attestation":"\#(later)"}"#)
        let second = try await sign(h)
        XCTAssertEqual(second.credentialID, first.credentialID)
        XCTAssertEqual(second.attestation, Data(repeating: 7, count: 300))
        let lines = await h.identity.requests.map(\.line)
        XCTAssertEqual(lines, ["GET /authenticate", "POST /passkeys/credential-attestation",
                               "GET /authenticate", "POST /passkeys/credential-attestation"])
        XCTAssertEqual(h.fake.prompts.count, 2)
    }

    func testAFailedAttestationRequestFailsTheSignatureAfterAnEarlierOneSucceeded() async throws {
        let h = harness()
        _ = try await sign(h)

        // Nothing earlier stands in for the answer this signature did not get.
        await h.identity.setAttestation(500, #"{"error":"server_error","error_description":"x"}"#)
        await expect(.identityUnavailable, h)
        await h.identity.setAttestation(404, #"{"error":"unknown_credential","error_description":"x"}"#)
        await expect(.passkeyRefused, h)
        let lines = await h.identity.requests.map(\.line)
        XCTAssertEqual(lines, Array(repeating: ["GET /authenticate", "POST /passkeys/credential-attestation"], count: 3)
            .flatMap { $0 })
        XCTAssertEqual(h.fake.prompts.count, 3)
    }

    func testAnAttestationIsCarriedAsReceived() async throws {
        // Sizes the bundle takes too: its own sizes apply after the signer's. An attestation signed with ML-DSA-87 is
        // larger than 4,096 bytes, since its signature alone is 4,627.
        let sizes: [(String, Data)] = [
            ("1 byte", Data(count: 1)),
            ("ES256", Data(hex: CatalogSigningFixtures.attestationHex)),
            ("4096 bytes", Data(count: 4_096)),
            ("4097 bytes", Data(repeating: 0xA5, count: 4_097)),
            ("ML-DSA-87", Data(repeating: 0xA5, count: 5_007)),
            ("16384 bytes", Data(repeating: 0xA5, count: 16_384)),
        ]
        for (name, bytes) in sizes {
            let h = harness()
            await h.identity.setAttestation(200, #"{"attestation":"\#(Base64URL.encode(bytes))"}"#)
            let bundle = try await sign(h)
            XCTAssertEqual(bundle.attestation, bytes, name)
            // What is sent is within a bundle's size, and reads back as the same bundle.
            let encoded = bundle.encoded()
            XCTAssertLessThanOrEqual(encoded.count, CatalogBundle.maxBytes, name)
            XCTAssertEqual(try CatalogBundle.decode(encoded), bundle, name)
        }
    }

    func testTheBundleTakesAnAttestationOfTheSizesTheSignerTakes() {
        // The bundle's own bound is the signer's (`attestationBytes`): one byte over builds no bundle.
        func bundle(attestation count: Int) throws -> CatalogBundle {
            try CatalogBundle(
                pointer: pointer, credentialID: CatalogSigningFixtures.credentialID, authenticatorData: Data(count: 37),
                clientDataJSON: Data("{}".utf8), signature: Data(count: 70), attestation: Data(count: count))
        }
        XCTAssertNoThrow(try bundle(attestation: CatalogSigner.attestationBytes.upperBound))
        XCTAssertThrowsError(try bundle(attestation: CatalogSigner.attestationBytes.upperBound + 1))
        XCTAssertThrowsError(try bundle(attestation: 0))
    }

    private func attestationBody(bytes count: Int) -> Data {
        Data(#"{"attestation":"\#(Base64URL.encode(Data(repeating: 0xA5, count: count)))"}"#.utf8)
    }

    func testAnAttestationOfUpTo16384BytesIsTakenFromTheIdentityService() {
        XCTAssertEqual(CatalogSigner.attestationBytes, 1...16_384)
        // 4,627 bytes is an ML-DSA-87 signature alone; an attestation that carries one is larger.
        for count in [1, 300, 4_096, 4_097, 4_627, 8_192, 16_383, 16_384] {
            let body = attestationBody(bytes: count)
            let text = CatalogSigner.attestation(in: body)
            XCTAssertEqual(text.flatMap(Base64URL.decode), Data(repeating: 0xA5, count: count), "\(count) bytes")
        }
    }

    func testAnAttestationOver16384BytesOrNotCanonicalBase64URLIsNotTaken() async {
        for count in [16_385, 32_768] {
            XCTAssertNil(CatalogSigner.attestation(in: attestationBody(bytes: count)), "\(count) bytes")
        }
        for body in [#"{"attestation":""}"#, #"{"attestation":"AAAA=="}"#, #"{"attestation":"AB"}"#, #"{"nope":1}"#, "not json"] {
            XCTAssertNil(CatalogSigner.attestation(in: Data(body.utf8)), body)
        }

        // The signature fails, and no bundle is returned.
        let h = harness()
        await h.identity.setAttestation(200, String(decoding: attestationBody(bytes: 16_385), as: UTF8.self))
        await expect(.signingFailed, h)
    }

    func testAttestationRefusalsMap() async {
        struct Down: Error {}
        let unauthorized = #"{"error":"unauthorized","error_description":"bad token"}"#
        let cases: [(Int, String, CatalogTagError)] = [
            (401, unauthorized, .httpFailure(401, "unauthorized")),
            (400, #"{"error":"invalid_credential_id","error_description":"x"}"#, .passkeyRefused),
            (404, #"{"error":"unknown_credential","error_description":"x"}"#, .passkeyRefused),
            (409, #"{"error":"credential_conflict","error_description":"x"}"#, .passkeyRefused),
            (422, #"{"error":"unsupported_key_type","error_description":"x"}"#, .passkeyRefused),
            (500, #"{"error":"server_error","error_description":"x"}"#, .identityUnavailable),
            // Any other status is the identity service's fault, and a body that isn't JSON never reaches the error.
            (403, #"{"error":"forbidden"}"#, .identityUnavailable),
            (429, "slow down", .identityUnavailable),
            (401, "<html>Proxy Authentication Required</html>", .httpFailure(401, "unauthorized")),
            (200, #"{"attestation":"AAAA=="}"#, .signingFailed),
            (200, #"{"attestation":""}"#, .signingFailed),
            (200, #"{"attestation":"AB"}"#, .signingFailed),
            (200, #"{"attestation":"\#(Base64URL.encode(Data(count: 16_385)))"}"#, .signingFailed),
            (200, #"{"nope":1}"#, .signingFailed),
            (200, "not json", .signingFailed),
        ]
        for (status, body, expected) in cases {
            let h = harness()
            await h.identity.setAttestation(status, body)
            await expect(expected, h)
        }

        // A transport failure on the attestation POST.
        let inner = IdentityStub()
        let h = harness(transport: PublishingTransport { request in
            if request.httpMethod == "POST" { throw Down() }
            return try await inner.transport(request)
        })
        await expect(.identityUnavailable, h)
    }
}

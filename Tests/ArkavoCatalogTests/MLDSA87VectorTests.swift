import CryptoKit
import Foundation
import Testing
@testable import ArkavoCatalog

/// Where the vectors file is: the `MLDSA87_VECTORS` environment variable, when it is set to a path.
enum MLDSA87VectorsFile {
    static let path = ProcessInfo.processInfo.environment["MLDSA87_VECTORS"].flatMap { $0.isEmpty ? nil : $0 }
}

/// The identity service's own ML-DSA-87 vectors, which authnz-rs's `mldsa87_vectors` example writes as
/// `mldsa87-vectors.json`: its key sets while both an ES256 and an ML-DSA-87 key are listed (`phase1`) and once the
/// ML-DSA-87 key is listed alone (`phase2`), a credential attestation with the passkey it names, and tokens a verifier
/// must refuse.
///
/// The file holds the private keys of the run that wrote it, so it is never in this repository: set `MLDSA87_VECTORS` to
/// its path. Without the variable these tests are skipped; with it, a file that cannot be read fails them.
///
/// Only the attestation is a token this library verifies. Every other COSE vector is a session token (a CWT, tag 61, over
/// a COSE_Sign1), which the server verifies and this library never does. They carry the same COSE rules, so each is read
/// here as the COSE_Sign1 inside it, without the attestation's content type, and put through the same steps as an
/// attestation: the envelope, the key the set lists for its kid, the signature.
@Suite(.enabled(if: MLDSA87VectorsFile.path != nil, "needs MLDSA87_VECTORS: the path of identity's mldsa87-vectors.json"))
struct MLDSA87VectorTests {
    private typealias Attestation = PasskeyCredentialAttestation

    // MARK: The file

    struct File: Decodable {
        struct KeySet: Decodable {
            struct JWKS: Decodable {
                struct Key: Decodable {
                    let kty: String, kid: String, alg: String
                    let pub: String?
                }

                let keys: [Key]
            }

            let coseKeys: String
            let jwks: JWKS
        }

        struct KeySets: Decodable {
            let phase1: KeySet, phase2: KeySet
        }

        struct ES256Key: Decodable {
            let kid: String, x: String, y: String
        }

        struct MLDSA87Key: Decodable {
            let kid: String, publicKey: String, seed: String
        }

        struct Passkey: Decodable {
            let account: String, credentialId: String, rpId: String, d: String, x: String, y: String
        }

        struct Keys: Decodable {
            let es256Withdrawn: ES256Key, mlDsa87: MLDSA87Key, passkey: Passkey
        }

        struct Vector: Decodable {
            let name: String, kind: String, expect: String, keySet: String, token: String
            let reason: String?
        }

        let issuer: String
        let iat: Int64, verifyAt: Int64, skewSeconds: Int64
        let keySets: KeySets
        let keys: Keys
        let vectors: [Vector]

        func vector(_ name: String) throws -> Vector {
            try #require(vectors.first { $0.name == name }, "the file has no vector named \(name)")
        }
    }

    private static func load() throws -> File {
        let data = try Data(contentsOf: URL(fileURLWithPath: try #require(MLDSA87VectorsFile.path)))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(File.self, from: data)
    }

    private static func bytes(_ base64URL: String) throws -> Data {
        try #require(Base64URL.decode(base64URL), "not canonical unpadded base64url")
    }

    /// kid → key, as `IdentityKeySetParser` reads the named set.
    private static func keys(_ file: File, _ name: String) throws -> [Data: IdentityKey] {
        let set = name == "phase1" ? file.keySets.phase1 : file.keySets.phase2
        #expect(name == "phase1" || name == "phase2", "an unknown key set \(name)")
        return try #require(IdentityKeySetParser.parse(try bytes(set.coseKeys)), "the \(name) set does not parse")
    }

    /// The RFC 7638 thumbprint of a JWK whose required members, in lexicographic order, are `members`.
    private static func thumbprint(_ members: [(String, String)]) -> Data {
        let json = "{" + members.map { #""\#($0.0)":"\#($0.1)""# }.joined(separator: ",") + "}"
        return Data(SHA256.hash(data: Data(json.utf8)))
    }

    // MARK: The key sets

    @Test
    func theClockAndSkewAreTheContractValues() throws {
        let file = try Self.load()
        #expect(file.skewSeconds == Attestation.maxClockSkew)
        #expect(file.verifyAt >= file.iat)
    }

    /// Phase 1 lists the ES256 key and the ML-DSA-87 key, each under its own kid with its own algorithm.
    @Test
    func thePhase1SetListsBothKeys() throws {
        let file = try Self.load()
        let set = try Self.bytes(file.keySets.phase1.coseKeys)
        #expect(set.count <= 16_384)
        let keys = try Self.keys(file, "phase1")
        #expect(keys.count == 2)

        let es256 = try #require(keys[try Self.bytes(file.keys.es256Withdrawn.kid)])
        #expect(es256.algorithm == .es256)
        let point = Data([0x04]) + (try Self.bytes(file.keys.es256Withdrawn.x)) + (try Self.bytes(file.keys.es256Withdrawn.y))
        #expect(es256.es256?.x963Representation == point)

        let mlDSA = try #require(keys[try Self.bytes(file.keys.mlDsa87.kid)])
        #expect(mlDSA.algorithm == .mlDSA87)
        #expect(mlDSA.mlDSA87 == (try Self.bytes(file.keys.mlDsa87.publicKey)))
    }

    /// Phase 2 lists exactly the ML-DSA-87 key, under its kid.
    @Test
    func thePhase2SetListsExactlyTheMLDSA87Key() throws {
        let file = try Self.load()
        let set = try Self.bytes(file.keySets.phase2.coseKeys)
        #expect(set.count <= 16_384)
        let keys = try Self.keys(file, "phase2")
        #expect(keys.count == 1)
        let kid = try Self.bytes(file.keys.mlDsa87.kid)
        let key = try #require(keys[kid])
        #expect(key.algorithm == .mlDSA87)
        #expect(key.es256 == nil)
        let pub = try Self.bytes(file.keys.mlDsa87.publicKey)
        #expect(pub.count == IdentityKey.mlDSA87PublicKeyBytes)
        #expect(key.mlDSA87 == pub)
        #expect(keys[try Self.bytes(file.keys.es256Withdrawn.kid)] == nil)
    }

    /// Each kid in the sets is its key's RFC 7638 thumbprint, computed here from the key itself: `alg`, `kty`, `pub` for
    /// the ML-DSA-87 key and `crv`, `kty`, `x`, `y` for the ES256 one. The parser does not check this; the sets do hold it.
    @Test
    func eachKidIsItsKeysThumbprint() throws {
        let file = try Self.load()
        for name in ["phase1", "phase2"] {
            for (kid, key) in try Self.keys(file, name) {
                switch key {
                case .mlDSA87(let key):
                    #expect(kid.count == 32)
                    #expect(kid == Self.thumbprint([("alg", "ML-DSA-87"), ("kty", "AKP"),
                                                    ("pub", Base64URL.encode(key.rawRepresentation))]), "\(name)")
                case .es256(let key):
                    let point = key.x963Representation
                    #expect(kid == Self.thumbprint([("crv", "P-256"), ("kty", "EC"), ("x", Base64URL.encode(point[1..<33])),
                                                    ("y", Base64URL.encode(point[33..<65]))]), "\(name)")
                }
            }
        }
    }

    /// The JWK form of each set names the same ML-DSA-87 key under the same kid.
    @Test
    func theJWKSetsNameTheSameMLDSA87Key() throws {
        let file = try Self.load()
        for set in [file.keySets.phase1, file.keySets.phase2] {
            let jwk = try #require(set.jwks.keys.first { $0.kty == "AKP" })
            #expect(jwk.alg == "ML-DSA-87")
            #expect(jwk.kid == file.keys.mlDsa87.kid)
            #expect(jwk.pub == file.keys.mlDsa87.publicKey)
        }
        #expect(file.keySets.phase2.jwks.keys.count == 1)
    }

    /// CryptoKit derives the same ML-DSA-87 public key from the file's seed as the identity service did.
    @Test
    func cryptoKitDerivesTheSamePublicKeyFromTheSeed() throws {
        let file = try Self.load()
        let seed = CatalogV2Fixture.hex(file.keys.mlDsa87.seed)
        #expect(seed.count == 32)
        let key = try MLDSA87.PrivateKey(seedRepresentation: seed, publicKey: nil)
        #expect(key.publicKey.rawRepresentation == (try Self.bytes(file.keys.mlDsa87.publicKey)))
    }

    // MARK: The credential attestation

    /// The attestation verifies under the key each set lists for its kid, at the file's clock, and attests the passkey
    /// the file names. Its issuer is the one the file was written for.
    @Test(arguments: ["phase1", "phase2"])
    func theCredentialAttestationVerifiesUnderEachSet(_ set: String) throws {
        let file = try Self.load()
        let vector = try file.vector("credential_attestation")
        #expect(vector.expect == "accept")
        let bytes = try Self.bytes(vector.token)
        #expect((4_097...16_384).contains(bytes.count))

        let envelope = try Attestation.envelope(bytes)
        #expect(envelope.keyID == (try Self.bytes(file.keys.mlDsa87.kid)))
        #expect(envelope.signature.algorithm == .mlDSA87)
        let key = try #require(try Self.keys(file, set)[envelope.keyID])
        #expect(key.algorithm == .mlDSA87)

        let passkey = file.keys.passkey
        let credential = try Attestation.verify(envelope, key: key, now: file.verifyAt, issuer: file.issuer,
                                                relyingPartyID: passkey.rpId)
        #expect(Array(credential.subject.utf8) == Array(passkey.account.utf8))
        #expect(credential.credentialID == (try Self.bytes(passkey.credentialId)))
        #expect(credential.issuedAt == file.iat)
        let point = Data([0x04]) + (try Self.bytes(passkey.x)) + (try Self.bytes(passkey.y))
        #expect(credential.publicKey.x963Representation == point)
        // The passkey's private scalar in the file is that key's.
        #expect(try P256.Signing.PrivateKey(rawRepresentation: try Self.bytes(passkey.d)).publicKey.x963Representation == point)

        // The clock: `iat` may lead `now` by the skew and no more.
        #expect(try Attestation.verify(envelope, key: key, now: file.iat - file.skewSeconds, issuer: file.issuer,
                                       relyingPartyID: passkey.rpId).issuedAt == file.iat)
        #expect(throws: CatalogBundleError.attestationFromFuture) {
            try Attestation.verify(envelope, key: key, now: file.iat - file.skewSeconds - 1, issuer: file.issuer,
                                   relyingPartyID: passkey.rpId)
        }

        // The reader an app calls accepts identity.arkavo.net's attestations alone: one written for another issuer has a
        // good signature and is refused for its claims.
        if Self.isForThisIssuer(file) {
            #expect(try Attestation.verify(envelope, key: key, now: file.verifyAt).issuedAt == file.iat)
        } else {
            #expect(throws: CatalogBundleError.attestationClaims) {
                try Attestation.verify(envelope, key: key, now: file.verifyAt)
            }
        }
    }

    private static func isForThisIssuer(_ file: File) -> Bool {
        file.issuer.utf8.elementsEqual(Attestation.issuer.utf8)
            && file.keys.passkey.rpId.utf8.elementsEqual(Attestation.relyingPartyID.utf8)
    }

    /// The attestation is refused once a byte of it changes, under the ES256 key of the Phase 1 set, and under a key set
    /// that does not list its kid.
    @Test
    func theCredentialAttestationIsRefusedWhenChangedOrUnderAnotherKey() throws {
        let file = try Self.load()
        let bytes = try Self.bytes(try file.vector("credential_attestation").token)
        let phase1 = try Self.keys(file, "phase1")
        let key = try #require(phase1[try Self.bytes(file.keys.mlDsa87.kid)])
        for offset in [1, IdentityKey.mlDSA87SignatureBytes, IdentityKey.mlDSA87SignatureBytes + 4] {
            var changed = bytes
            changed[changed.endIndex - offset] ^= 0x01
            let envelope = try Attestation.envelope(changed)
            #expect(!Attestation.isSigned(envelope, by: key), "a byte \(offset) from the end")
            #expect(throws: CatalogBundleError.attestationSignature) {
                try Attestation.verify(envelope, key: key, now: file.verifyAt, issuer: file.issuer,
                                       relyingPartyID: file.keys.passkey.rpId)
            }
        }
        let envelope = try Attestation.envelope(bytes)
        let es256 = try #require(phase1[try Self.bytes(file.keys.es256Withdrawn.kid)])
        #expect(throws: CatalogBundleError.attestationSignature) {
            try Attestation.verify(envelope, key: es256, now: file.verifyAt, issuer: file.issuer,
                                   relyingPartyID: file.keys.passkey.rpId)
        }
    }

    /// The whole catalog chain over the file: the key set as served, the attestation, and a pointer the passkey signs
    /// here. It verifies when the file was written for identity.arkavo.net; for any other issuer the attestation's claims
    /// end it, after the key lookup and the signature.
    @Test(arguments: ["phase1", "phase2"])
    func aBundleSignedByTheNamedPasskeyGoesThroughTheWholeChain(_ set: String) async throws {
        let file = try Self.load()
        let passkey = file.keys.passkey
        let attestation = try Self.bytes(try file.vector("credential_attestation").token)
        let credentialKey = try P256.Signing.PrivateKey(rawRepresentation: try Self.bytes(passkey.d))
        let pointer = try CatalogPointer(owner: passkey.account, seq: 1, catalogHash: CatalogV2Fixture.documentHash,
                                         catalogSize: 97, indexHash: CatalogV2Fixture.indexHash,
                                         issuedAt: Date(timeIntervalSince1970: TimeInterval(file.iat)))
        let challenge = Base64URL.encode(Data(SHA256.hash(data: pointer.bytes)))
        let clientData = Data(#"{"type":"webauthn.get","challenge":"\#(challenge)","origin":"\#(file.issuer)"}"#.utf8)
        let authenticatorData = Data(SHA256.hash(data: Data(passkey.rpId.utf8))) + Data([0x05, 0x00, 0x00, 0x00, 0x00])
        let bundle = try CatalogBundle(
            pointer: pointer.bytes, credentialID: try Self.bytes(passkey.credentialId),
            authenticatorData: authenticatorData, clientDataJSON: clientData,
            signature: CatalogV2Fixture.assertionSignature(authenticatorData: authenticatorData, clientData: clientData,
                                                           key: credentialKey),
            attestation: attestation)
        let decoded = try CatalogBundle.decode(bundle.encoded())
        let keys = StaticKeys(try Self.keys(file, set))

        if Self.isForThisIssuer(file) {
            let verified = try await CatalogBundleVerifier.verify(decoded, subject: passkey.account, keys: keys,
                                                                  now: file.verifyAt)
            #expect(verified.pointer.seq == 1)
            #expect(verified.credentialID == (try Self.bytes(passkey.credentialId)))
        } else {
            await #expect(throws: CatalogBundleError.attestationClaims) {
                try await CatalogBundleVerifier.verify(decoded, subject: passkey.account, keys: keys, now: file.verifyAt)
            }
        }
        #expect(await keys.requests == [try Self.bytes(file.keys.mlDsa87.kid)])
    }

    // MARK: Every COSE vector

    /// Where a token stops, or that it does not.
    enum Decision: Equatable {
        /// The COSE_Sign1 breaks the envelope's rules: its alg, an alg in the unprotected header, its signature's size.
        case envelope
        /// The set lists no key for the kid.
        case unknownKey
        /// The key the set lists for the kid did not make the signature, or is a key of another algorithm.
        case signature
        case accepted
    }

    /// The token as a COSE_Sign1: a CWT's tag 61 is taken off, and nothing else is changed.
    private static func sign1(_ vector: File.Vector) throws -> Data {
        let bytes = try bytes(vector.token)
        return bytes.starts(with: [0xD8, 0x3D]) ? bytes.dropFirst(2) : bytes
    }

    /// The steps an attestation goes through, for any COSE token: the envelope without a content type, the one key the
    /// set lists for the kid, then the signature under that key.
    private static func decide(_ vector: File.Vector, keys: [Data: IdentityKey]) throws -> Decision {
        guard let envelope = try? Attestation.sign1(try sign1(vector), contentType: nil) else { return .envelope }
        guard let key = keys[envelope.keyID] else { return .unknownKey }
        return Attestation.isSigned(envelope, by: key) ? .accepted : .signature
    }

    private static func isCOSE(_ vector: File.Vector) -> Bool { vector.name != "id_token" }

    /// Every COSE vector in the file is accepted or refused as the file says, under the key set it names. The file's
    /// `id_token` is a JWS, which this library does not read.
    @Test
    func everyCOSEVectorIsAcceptedOrRefusedAsTheFileSays() throws {
        let file = try Self.load()
        let vectors = file.vectors.filter(Self.isCOSE)
        #expect(vectors.count >= 21)
        #expect(vectors.contains { $0.expect == "refuse" })
        for vector in vectors {
            let decision = try Self.decide(vector, keys: try Self.keys(file, vector.keySet))
            switch vector.expect {
            case "accept": #expect(decision == .accepted, "\(vector.name): \(vector.kind)")
            case "refuse": #expect(decision != .accepted, "\(vector.name): \(vector.reason ?? "")")
            default: Issue.record("\(vector.name) expects \(vector.expect)")
            }
        }
    }

    /// Each refusal the file names stops at the rule it is about.
    @Test(arguments: [
        ("refuse_flipped_signature", Decision.signature),
        ("refuse_alg_ml_dsa_44_with_87_key", .envelope),
        ("refuse_es256_header_with_akp_kid", .signature),
        ("refuse_unknown_kid", .unknownKey),
        ("refuse_alg_in_unprotected_header", .envelope),
        ("refuse_non_empty_context", .signature),
        ("refuse_withdrawn_es256_in_phase2", .unknownKey),
    ])
    func eachNamedRefusalStopsAtItsRule(_ name: String, _ expected: Decision) throws {
        let file = try Self.load()
        let vector = try file.vector(name)
        #expect(vector.expect == "refuse")
        #expect(try Self.decide(vector, keys: try Self.keys(file, vector.keySet)) == expected, "\(vector.reason ?? "")")
    }

    /// The ES256 token names the ML-DSA-87 key's kid, which the Phase 1 set lists, and the ES256 key it also lists is not
    /// tried. The same header under the ES256 key's own kid is the token Phase 1 accepts and Phase 2 has no key for.
    @Test
    func anES256HeaderIsCheckedOnlyWithTheKeyItsKidNames() throws {
        let file = try Self.load()
        let phase1 = try Self.keys(file, "phase1"), phase2 = try Self.keys(file, "phase2")

        let crossed = try Attestation.sign1(try Self.sign1(try file.vector("refuse_es256_header_with_akp_kid")), contentType: nil)
        #expect(crossed.signature.algorithm == .es256)
        #expect(crossed.keyID == (try Self.bytes(file.keys.mlDsa87.kid)))
        #expect(phase1[crossed.keyID]?.algorithm == .mlDSA87)

        let withdrawn = try file.vector("withdrawn_es256_in_phase1")
        #expect(withdrawn.expect == "accept")
        let envelope = try Attestation.sign1(try Self.sign1(withdrawn), contentType: nil)
        #expect(envelope.keyID == (try Self.bytes(file.keys.es256Withdrawn.kid)))
        #expect(try Self.decide(withdrawn, keys: phase1) == .accepted)
        #expect(try Self.decide(withdrawn, keys: phase2) == .unknownKey)
    }

    /// The unknown kid is in neither set, and the token with alg −48 or with alg in the unprotected header is refused
    /// whatever the set.
    @Test
    func theKeySetDoesNotChangeARefusal() throws {
        let file = try Self.load()
        for set in ["phase1", "phase2"] {
            let keys = try Self.keys(file, set)
            #expect(try Self.decide(try file.vector("refuse_unknown_kid"), keys: keys) == .unknownKey)
            #expect(try Self.decide(try file.vector("refuse_alg_ml_dsa_44_with_87_key"), keys: keys) == .envelope)
            #expect(try Self.decide(try file.vector("refuse_alg_in_unprotected_header"), keys: keys) == .envelope)
            #expect(try Self.decide(try file.vector("refuse_flipped_signature"), keys: keys) == .signature)
            #expect(try Self.decide(try file.vector("refuse_non_empty_context"), keys: keys) == .signature)
        }
    }

    /// No session token is read as a credential attestation, with its CWT tag or without it: accepted or refused, it is
    /// not an attestation envelope, and one read without the content type has claims `verify` refuses.
    @Test
    func noSessionTokenIsReadAsAnAttestation() throws {
        let file = try Self.load()
        let tokens = file.vectors.filter { Self.isCOSE($0) && $0.name != "credential_attestation" }
        #expect(tokens.count >= 20)
        for vector in tokens {
            #expect(throws: CatalogBundleError.attestationEnvelope, "\(vector.name)") {
                try Attestation.envelope(try Self.bytes(vector.token))
            }
            #expect(throws: CatalogBundleError.attestationEnvelope, "\(vector.name) without tag 61") {
                try Attestation.envelope(try Self.sign1(vector))
            }
            let keys = try Self.keys(file, vector.keySet)
            guard try Self.decide(vector, keys: keys) == .accepted,
                  let envelope = try? Attestation.sign1(try Self.sign1(vector), contentType: nil),
                  let key = keys[envelope.keyID] else { continue }
            #expect(throws: CatalogBundleError.attestationClaims, "\(vector.name)") {
                try Attestation.verify(envelope, key: key, now: file.verifyAt, issuer: file.issuer,
                                       relyingPartyID: file.keys.passkey.rpId)
            }
        }
    }
}

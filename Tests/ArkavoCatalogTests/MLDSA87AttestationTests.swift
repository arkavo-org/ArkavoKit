import CryptoKit
import Foundation
import Testing
@testable import ArkavoCatalog

/// Credential attestations signed with ML-DSA-87 (COSE alg −50), beside the ES256 ones. The key is the one the key set
/// lists for the kid, and the protected `alg` must be that key's algorithm. Every attestation here is minted with
/// CryptoKit and validly signed, so only the rule under test fails.
struct MLDSA87AttestationTests {
    private typealias Fixture = CatalogV2Fixture
    private typealias Attestation = PasskeyCredentialAttestation

    /// Later than the golden `iat`.
    private static let later: Int64 = 1_800_000_000
    private static let signatureBytes = 4_627

    struct Case: Sendable, CustomTestStringConvertible {
        let label: String
        let bytes: Data
        init(_ label: String, _ bytes: Data) { self.label = label; self.bytes = bytes }
        var testDescription: String { label }
    }

    private static func verify(_ bytes: Data, key: IdentityKey = Fixture.mlDSAKey,
                               now: Int64 = later) throws -> PasskeyCredential {
        try Attestation.verify(try Attestation.envelope(bytes), key: key, now: now)
    }

    /// `bytes` with one bit flipped in the byte `offset` from the end.
    private static func flipped(_ bytes: Data, fromEnd offset: Int) -> Data {
        var bytes = bytes
        bytes[bytes.endIndex - offset] ^= 0x01
        return bytes
    }

    // MARK: The contract values

    @Test
    func theAlgorithmsAndSizesAreTheContractValues() throws {
        #expect(IdentityKeyAlgorithm.es256.rawValue == -7)
        #expect(IdentityKeyAlgorithm.mlDSA87.rawValue == -50)
        #expect(IdentityKeyAlgorithm.allCases == [.es256, .mlDSA87])
        #expect(IdentityKey.mlDSA87PublicKeyBytes == 2_592)
        #expect(IdentityKey.mlDSA87SignatureBytes == 4_627)
        #expect(Fixture.mlDSAPublicKey.count == 2_592)
        #expect(Fixture.mlDSAKID.count == 32)
        #expect(Fixture.mlDSAKey.algorithm == .mlDSA87)
        #expect(Fixture.idpKey.algorithm == .es256)
        #expect(try Fixture.mlDSAPrivateKey.signature(for: Data()).count == 4_627)
    }

    /// The fixture's kid is the thumbprint of the JWK members in lexicographic order, base64url without padding.
    @Test
    func theKidIsTheThumbprintOfTheSortedJWKMembers() {
        let pub = Base64URL.encode(Fixture.mlDSAPublicKey)
        // 2,592 bytes are 3,456 base64url characters, with no padding to leave out.
        #expect(pub.utf8.count == 3_456)
        #expect(!pub.contains("=") && !pub.contains("+") && !pub.contains("/"))
        let jwk = #"{"alg":"ML-DSA-87","kty":"AKP","pub":""# + pub + #""}"#
        #expect(Fixture.mlDSAKID == Data(SHA256.hash(data: Data(jwk.utf8))))
    }

    // MARK: Accepted

    @Test
    func anMLDSA87AttestationVerifies() throws {
        let bytes = Fixture.mintMLDSAAttestation()
        // Past the 4,096 bytes an ES256 attestation's reader allowed, and within the 16,384 a bundle carries.
        #expect((4_097...16_384).contains(bytes.count))
        let envelope = try Attestation.envelope(bytes)
        #expect(envelope.keyID == Fixture.mlDSAKID)
        #expect(envelope.signature.algorithm == .mlDSA87)
        #expect(envelope.payload == TestCBOR.map(Fixture.goldenClaims).data)
        guard case .mlDSA87(let signature) = envelope.signature else {
            Issue.record("the signature is ML-DSA-87")
            return
        }
        #expect(signature == bytes.suffix(Self.signatureBytes))
        let credential = try Attestation.verify(envelope, key: Fixture.mlDSAKey, now: Self.later)
        #expect(Array(credential.subject.utf8) == Array(Fixture.subject.utf8))
        #expect(credential.credentialID == Fixture.credentialID)
        #expect(credential.issuedAt == 1_760_000_000)
        #expect(credential.publicKey.x963Representation == Fixture.credentialPrivateKey.publicKey.x963Representation)
        #expect(credential.handle == nil)
    }

    @Test
    func untaggedVerifies() throws {
        #expect(try Self.verify(Fixture.mintMLDSAAttestation(tag: nil)).credentialID == Fixture.credentialID)
    }

    /// ML-DSA signing is randomized: two attestations of the same header and claims differ and both verify.
    @Test
    func twoSignaturesOfTheSameAttestationBothVerify() throws {
        let first = Fixture.mintMLDSAAttestation(), second = Fixture.mintMLDSAAttestation()
        #expect(first != second)
        #expect(first.dropLast(Self.signatureBytes) == second.dropLast(Self.signatureBytes))
        #expect(try Self.verify(first).issuedAt == 1_760_000_000)
        #expect(try Self.verify(second).issuedAt == 1_760_000_000)
    }

    /// A signature over the empty context given explicitly is the signature with no context.
    @Test
    func anExplicitlyEmptyContextVerifies() throws {
        #expect(try Self.verify(Fixture.mintMLDSAAttestation(context: Data())).issuedAt == 1_760_000_000)
    }

    @Test
    func theAttestedHandleIsReadFromAnMLDSA87Attestation() throws {
        let claims = TestCBOR.map([(.text("arkavo_handle"), .text("alice.arkavo.social"))])
        let bytes = Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected() + [(.uint(15), claims)])
        #expect(try Self.verify(bytes).handle.map { Array($0.utf8) } == Array("alice.arkavo.social".utf8))
    }

    @Test
    func theClaimsAndTheClockAreCheckedAsForES256() {
        let typ = Fixture.mintMLDSAAttestation(claims: .map(Fixture.goldenClaims("typ", .text("cwt"))))
        #expect(throws: CatalogBundleError.attestationClaims) { try Self.verify(typ) }
        #expect(throws: CatalogBundleError.attestationFromFuture) {
            try Self.verify(Fixture.mintMLDSAAttestation(), now: 1_759_999_939)
        }
    }

    // MARK: The signature

    private static let signatureRefusals: [Case] = {
        let valid = Fixture.mintMLDSAAttestation()
        let other = try! MLDSA87.PrivateKey(seedRepresentation: Data(repeating: 0x43, count: 32), publicKey: nil)
        let later = Fixture.mintMLDSAAttestation(claims: .map(Fixture.goldenClaims("iat", .uint(1_760_000_001))))
        return [
            .init("the last signature byte flipped", flipped(valid, fromEnd: 1)),
            .init("the first signature byte flipped", flipped(valid, fromEnd: signatureBytes)),
            .init("a signature byte in the middle flipped", flipped(valid, fromEnd: signatureBytes / 2)),
            .init("a payload byte flipped", flipped(valid, fromEnd: signatureBytes + 4)),
            .init("a signature of all zeroes", valid.dropLast(signatureBytes) + Data(count: signatureBytes)),
            .init("a signature by another ML-DSA-87 key", Fixture.mintMLDSAAttestation(signer: other)),
            .init("the signature of another attestation", later.dropLast(signatureBytes) + valid.suffix(signatureBytes)),
            .init("a signature over a non-empty context", Fixture.mintMLDSAAttestation(context: Data("arkavo".utf8))),
            .init("a signature over a one-byte context", Fixture.mintMLDSAAttestation(context: Data([0x00]))),
        ]
    }()

    @Test(arguments: signatureRefusals)
    func refusesASignatureTheKeyDidNotMake(_ refusal: Case) throws {
        let envelope = try Attestation.envelope(refusal.bytes)
        #expect(envelope.keyID == Fixture.mlDSAKID)
        #expect(throws: CatalogBundleError.attestationSignature) {
            try Attestation.verify(envelope, key: Fixture.mlDSAKey, now: Self.later)
        }
    }

    // MARK: The key's algorithm

    /// An ES256 attestation the ES256 IdP key really signed, under a header that names the ML-DSA-87 key's kid. The key
    /// for that kid is ML-DSA-87, so it is refused, though the ES256 key would verify it.
    private static let es256UnderTheMLDSAKid = Fixture.mintAttestation(kid: .bytes(Array(Fixture.mlDSAKID)))
    /// An ML-DSA-87 attestation the ML-DSA-87 IdP key really signed, under a header that names the ES256 key's kid.
    private static let mlDSAUnderTheES256Kid = Fixture.mintMLDSAAttestation(
        protected: Fixture.mlDSAProtected(kid: Fixture.goldenKID))

    @Test
    func anES256AttestationIsRefusedUnderAnMLDSA87Key() throws {
        let envelope = try Attestation.envelope(Self.es256UnderTheMLDSAKid)
        #expect(envelope.keyID == Fixture.mlDSAKID)
        #expect(envelope.signature.algorithm == .es256)
        #expect(try Attestation.verify(envelope, key: Fixture.idpKey, now: Self.later).issuedAt == 1_760_000_000)
        #expect(throws: CatalogBundleError.attestationSignature) {
            try Attestation.verify(envelope, key: Fixture.mlDSAKey, now: Self.later)
        }
        #expect(throws: CatalogBundleError.attestationSignature) {
            try Self.verify(Fixture.goldenAttestation, key: Fixture.mlDSAKey)
        }
    }

    @Test
    func anMLDSA87AttestationIsRefusedUnderAnES256Key() throws {
        let envelope = try Attestation.envelope(Self.mlDSAUnderTheES256Kid)
        #expect(envelope.keyID == Fixture.goldenKID)
        #expect(try Attestation.verify(envelope, key: Fixture.mlDSAKey, now: Self.later).issuedAt == 1_760_000_000)
        #expect(throws: CatalogBundleError.attestationSignature) {
            try Attestation.verify(envelope, key: Fixture.idpKey, now: Self.later)
        }
        #expect(throws: CatalogBundleError.attestationSignature) {
            try Self.verify(Fixture.mintMLDSAAttestation(), key: Fixture.idpKey)
        }
    }

    /// The algorithm is refused before the claims are read: a wrong-kind key gives `.attestationSignature` even when the
    /// claims are not a credential.
    @Test
    func theAlgorithmIsCheckedBeforeTheClaims() {
        let badClaims = Fixture.mintMLDSAAttestation(claims: .map([(.uint(1), .text("https://identity.arkavo.net"))]))
        #expect(throws: CatalogBundleError.attestationSignature) { try Self.verify(badClaims, key: Fixture.idpKey) }
        #expect(throws: CatalogBundleError.attestationClaims) { try Self.verify(badClaims) }
    }

    // MARK: The envelope

    private static let envelopeRefusals: [Case] = {
        let valid = Fixture.mintMLDSAAttestation()
        let head = valid.dropLast(signatureBytes + 3)
        let signature = valid.suffix(signatureBytes)
        func withSignature(_ signature: Data) -> Data { head + TestCBOR.bytes(Array(signature)).data }
        return [
            // The other ML-DSA parameter sets, over a signature the ML-DSA-87 key really made.
            .init("protected alg −48 (ML-DSA-44)", Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(alg: .nint(47)))),
            .init("protected alg −49 (ML-DSA-65)", Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(alg: .nint(48)))),
            .init("protected alg −51", Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(alg: .nint(50)))),
            .init("protected alg +50", Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(alg: .uint(50)))),
            .init("protected alg as the text ML-DSA-87",
                  Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(alg: .text("ML-DSA-87")))),
            .init("protected alg ES256 over an ML-DSA-87 signature",
                  Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(alg: .nint(6)))),
            .init("no alg", Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(alg: nil))),
            .init("alg only in the unprotected map", Fixture.mintMLDSAAttestation(
                protected: Fixture.mlDSAProtected(alg: nil), unprotected: .map([(.uint(1), .nint(49))]))),
            .init("alg in the unprotected map too", Fixture.mintMLDSAAttestation(unprotected: .map([(.uint(1), .nint(49))]))),
            .init("alg ES256 in the unprotected map", Fixture.mintMLDSAAttestation(unprotected: .map([(.uint(1), .nint(6))]))),
            .init("alg in the unprotected map after another label", Fixture.mintMLDSAAttestation(
                unprotected: .map([(.uint(4), .bytes(Array(Fixture.mlDSAKID))), (.uint(1), .nint(49))]))),
            .init("a 4626-byte signature", withSignature(signature.dropLast())),
            .init("a 4628-byte signature", withSignature(signature + Data([0x00]))),
            .init("a 64-byte signature", withSignature(signature.prefix(64))),
            .init("an empty signature", withSignature(Data())),
        ]
    }()

    @Test(arguments: envelopeRefusals)
    func refusesWhatIsNotAnAttestationEnvelope(_ refusal: Case) {
        #expect(throws: CatalogBundleError.attestationEnvelope) { try Attestation.envelope(refusal.bytes) }
    }

    /// The splice the envelope refusals use rebuilds a valid attestation when it is given the signature back.
    @Test
    func theSignatureIsTheLast4627BytesAfterAThreeByteHead() throws {
        let valid = Fixture.mintMLDSAAttestation()
        let head = valid.dropLast(Self.signatureBytes + 3)
        #expect(head + TestCBOR.bytes(Array(valid.suffix(Self.signatureBytes))).data == valid)
    }

    @Test
    func anUnprotectedMapWithoutAlgRefusesNothing() throws {
        let bytes = Fixture.mintMLDSAAttestation(
            unprotected: .map([(.uint(4), .bytes(Array("another-kid".utf8))), (.text("alg"), .nint(49))]))
        #expect(try Attestation.envelope(bytes).keyID == Fixture.mlDSAKID)
        #expect(try Self.verify(bytes).issuedAt == 1_760_000_000)
    }

    // MARK: In a bundle, under a parsed key set

    private static let unlistedKID = Fixture.akpThumbprint(pub: Data(repeating: 0x01, count: 2_592))

    /// A lookup over what `IdentityKeySetParser` reads from `set`.
    private static func keys(_ set: Data) throws -> StaticKeys {
        StaticKeys(try #require(IdentityKeySetParser.parse(set)))
    }

    private static func verify(bundle: Data, keys: StaticKeys) async throws -> VerifiedCatalogPointer {
        try await CatalogBundleVerifier.verify(try CatalogBundle.decode(bundle), subject: Fixture.subject, keys: keys,
                                               now: later)
    }

    /// The rollout: the set lists both keys, and an attestation of either algorithm verifies under the key its kid names.
    /// The lookup is asked for that kid alone.
    @Test
    func aMixedKeySetVerifiesAnAttestationOfEitherAlgorithm() async throws {
        let es256Keys = try Self.keys(Fixture.mixedKeySet)
        let es256 = try await Self.verify(bundle: Fixture.bundle(), keys: es256Keys)
        #expect(es256.pointer.seq == 7)
        #expect(await es256Keys.requests == [Fixture.goldenKID])

        let mlDSAKeys = try Self.keys(Fixture.mixedKeySet)
        let mlDSA = try await Self.verify(bundle: Fixture.bundle(credential: Fixture.mintMLDSAAttestation()), keys: mlDSAKeys)
        #expect(mlDSA == es256)
        #expect(await mlDSAKeys.requests == [Fixture.mlDSAKID])
    }

    /// After the cutover the set lists the ML-DSA-87 key alone: its attestations verify, and an ES256 one has no key.
    @Test
    func anMLDSA87OnlyKeySetRefusesAnES256Attestation() async throws {
        let set = TestCBOR.array([Fixture.akpKeySetEntry()]).data
        let verified = try await Self.verify(bundle: Fixture.bundle(credential: Fixture.mintMLDSAAttestation()),
                                             keys: try Self.keys(set))
        #expect(verified.credentialID == Fixture.credentialID)
        let keys = try Self.keys(set)
        await #expect(throws: CatalogBundleError.unknownKey) { try await Self.verify(bundle: Fixture.bundle(), keys: keys) }
        #expect(await keys.requests == [Fixture.goldenKID])
    }

    /// A validly signed attestation whose kid names the set's other key is refused: the set holds the key that signed it,
    /// but keys are not tried in turn.
    @Test(arguments: [Case("ES256 under the ML-DSA-87 kid", es256UnderTheMLDSAKid),
                      Case("ML-DSA-87 under the ES256 kid", mlDSAUnderTheES256Kid)])
    func aMixedKeySetNeverTriesTheOtherKey(_ test: Case) async throws {
        let keys = try Self.keys(Fixture.mixedKeySet)
        await #expect(throws: CatalogBundleError.attestationSignature) {
            try await Self.verify(bundle: Fixture.bundle(credential: test.bytes), keys: keys)
        }
        #expect(await keys.requests == [try PasskeyCredentialAttestation.envelope(test.bytes).keyID])
    }

    @Test
    func anUnlistedKidIsRefusedWithoutTryingTheListedKeys() async throws {
        let attestation = Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(kid: Self.unlistedKID))
        let keys = try Self.keys(Fixture.mixedKeySet)
        await #expect(throws: CatalogBundleError.unknownKey) {
            try await Self.verify(bundle: Fixture.bundle(credential: attestation), keys: keys)
        }
        #expect(await keys.requests == [Self.unlistedKID])
    }

    /// A key listed under a kid that is not its thumbprint is still the key for that kid, and for no other.
    @Test
    func aKeyIsFoundByTheKidTheSetGivesIt() async throws {
        let kid = Data("rotated-kid".utf8)
        let set = TestCBOR.array([Fixture.keySetEntry(), Fixture.akpKeySetEntry(kid: kid)]).data
        let underKid = Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected(kid: kid))
        #expect(try await Self.verify(bundle: Fixture.bundle(credential: underKid), keys: try Self.keys(set)).pointer.seq == 7)
        await #expect(throws: CatalogBundleError.unknownKey) {
            try await Self.verify(bundle: Fixture.bundle(credential: Fixture.mintMLDSAAttestation()), keys: try Self.keys(set))
        }
    }

    // MARK: The size of an attestation in a bundle

    /// A valid ML-DSA-87 attestation of exactly `count` bytes: the header carries an ignored label whose value pads it.
    private static func attestation(ofSize count: Int) throws -> Data {
        var padding = count - Fixture.mintMLDSAAttestation().count
        for _ in 0..<8 where padding >= 0 {
            let filler = TestCBOR.bytes([UInt8](repeating: 0xA5, count: padding))
            let bytes = Fixture.mintMLDSAAttestation(protected: Fixture.mlDSAProtected() + [(.uint(99), filler)])
            if bytes.count == count { return bytes }
            padding += count - bytes.count
        }
        throw CatalogBundleError.malformed
    }

    @Test
    func anAttestationOf16384BytesVerifiesInABundleAndOneMoreByteIsRefused() async throws {
        let largest = try Self.attestation(ofSize: 16_384)
        #expect(try Self.verify(largest).credentialID == Fixture.credentialID)
        let bundle = Fixture.bundle(credential: largest)
        #expect(bundle.count <= CatalogBundle.maxBytes)
        #expect(try CatalogBundle.decode(bundle).attestation.count == 16_384)
        #expect(try await Self.verify(bundle: bundle, keys: try Self.keys(Fixture.mixedKeySet)).pointer.seq == 7)

        // One byte more is a valid attestation that no bundle carries.
        let tooLarge = try Self.attestation(ofSize: 16_385)
        #expect(try Self.verify(tooLarge).credentialID == Fixture.credentialID)
        #expect(throws: CatalogBundleError.malformed) { try CatalogBundle.decode(Fixture.bundle(credential: tooLarge)) }
        #expect(throws: CatalogBundleError.malformed) {
            try CatalogBundle(pointer: Fixture.pointer, credentialID: Fixture.credentialID,
                              authenticatorData: Fixture.authenticatorData, clientDataJSON: Fixture.clientData,
                              signature: Fixture.assertionSignature(), attestation: tooLarge)
        }
    }

    /// An attestation between the old 4,096-byte bound and the new one, as every ML-DSA-87 attestation is: the smallest
    /// this fixture mints, then padded ones.
    @Test(arguments: [nil, 5_000, 8_192, 12_288])
    func anAttestationOver4096BytesIsCarriedAndVerified(_ count: Int?) async throws {
        let attestation = try count.map { try Self.attestation(ofSize: $0) } ?? Fixture.mintMLDSAAttestation()
        #expect((4_097...16_384).contains(attestation.count))
        if let count { #expect(attestation.count == count) }
        let bundle = try CatalogBundle.decode(Fixture.bundle(credential: attestation))
        #expect(bundle.attestation == attestation)
        #expect(try CatalogBundle.decode(bundle.encoded()) == bundle)
        let verified = try await CatalogBundleVerifier.verify(bundle, subject: Fixture.subject,
                                                              keys: try Self.keys(Fixture.mixedKeySet), now: Self.later)
        #expect(verified.credentialID == Fixture.credentialID)
    }
}

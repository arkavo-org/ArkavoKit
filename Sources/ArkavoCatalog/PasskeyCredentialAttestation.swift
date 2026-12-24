import CryptoKit
import Foundation

/// identity.arkavo.net's COSE_Sign1 credential attestation, split but not yet verified. The
/// envelope is checked; the payload is not read until its signature verifies. It holds the IdP's signature, so it prints and
/// reflects as a fixed text.
public struct CredentialAttestationEnvelope: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    /// The protected header's `kid`: non-empty and opaque, compared as bytes.
    public let keyID: Data
    /// The protected header and the payload exactly as received; the signature covers these bytes.
    let protected: Data, payload: Data
    let signature: Signature

    /// The signature, of the kind and size the protected header's `alg` names. The header says only which kind of key
    /// could have made it; `verify` refuses a key of any other kind.
    enum Signature: Sendable {
        case es256(P256.Signing.ECDSASignature)
        case mlDSA87(Data)

        /// Nil when `bytes` is not the size `algorithm` signs: 64 for ES256 (r‖s), 4,627 for ML-DSA-87.
        fileprivate init?(algorithm: IdentityKeyAlgorithm, bytes: [UInt8]) {
            switch algorithm {
            case .es256:
                guard bytes.count == 64, let signature = try? P256.Signing.ECDSASignature(rawRepresentation: bytes) else {
                    return nil
                }
                self = .es256(signature)
            case .mlDSA87:
                guard bytes.count == IdentityKey.mlDSA87SignatureBytes else { return nil }
                self = .mlDSA87(Data(bytes))
            }
        }

        var algorithm: IdentityKeyAlgorithm {
            switch self {
            case .es256: .es256
            case .mlDSA87: .mlDSA87
            }
        }
    }

    /// Only `PasskeyCredentialAttestation.sign1` makes one (`envelope` for an attestation), so `keyID` always comes
    /// from the `protected` bytes beside it. One made for another content type is not an attestation.
    fileprivate init(keyID: Data, protected: Data, payload: Data, signature: Signature) {
        self.keyID = keyID
        self.protected = protected
        self.payload = payload
        self.signature = signature
    }

    public var description: String { "Credential attestation" }
    public var debugDescription: String { "Credential attestation" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// The passkey credential the IdP attested: `subject`'s credential `credentialID` had `publicKey` at `issuedAt`.
public struct PasskeyCredential: Sendable {
    public let subject: String
    public let credentialID: Data
    public let publicKey: P256.Signing.PublicKey
    public let issuedAt: Int64
    /// The account's permanent handle (`alice.arkavo.social`), when the IdP attested one in the protected header's CWT
    /// Claims. Nil when the attestation carries none, as older ones don't, or carries one this reader can't use.
    public let handle: String?
}

/// The reader's rules for authnz-rs `credential_attestation.rs`. `envelope` refuses anything
/// that is not one with `.attestationEnvelope`. `verify` checks the signature (`.attestationSignature`), then the claims
/// (`.attestationClaims`), then the clock (`.attestationFromFuture`). Looking up the key for `keyID`, and binding the subject
/// and credential id to the bundle, are the caller's. Text is compared as UTF-8 bytes, never with `String ==`.
///
/// An attestation is signed with ES256 or with ML-DSA-87 (`IdentityKeyAlgorithm`). The key is the one the key set lists
/// for the envelope's kid, never one found by trying keys in turn, and the protected header's `alg` must be that key's
/// algorithm: the header alone never chooses how a signature is checked.
public enum PasskeyCredentialAttestation {
    public static let contentType = "application/arkavo-passkey-credential+cbor"
    public static let typ = "arkavo-passkey-credential"
    public static let issuer = "https://identity.arkavo.net"
    public static let relyingPartyID = "identity.arkavo.net"
    /// How far `iat` may lie after the device's clock, in seconds. There is no lower bound and no expiry.
    public static let maxClockSkew: Int64 = 60

    private static let claimNames = ["typ", "iss", "sub", "credentialId", "publicKey", "rpId", "iat"]
    /// The protected header's CWT Claims (RFC 9597), and the claim in it that carries the handle.
    static let cwtClaimsLabel: UInt64 = 15
    static let handleClaim = "arkavo_handle"

    /// COSE_Sign1 tagged 18 or untagged, with nothing after it: `[protected bstr, unprotected map, payload bstr,
    /// signature bstr]`. The protected header is one map with no repeated label: alg ES256 (−7) or ML-DSA-87 (−50), the
    /// content type, a non-empty byte-string kid and no crit. The signature is the size that alg signs: 64 bytes for
    /// ES256, 4,627 for ML-DSA-87. An unprotected map that carries alg (1) is refused. Other int and text labels, and the
    /// rest of the unprotected map, refuse nothing; `verify` reads the handle from label 15.
    public static func envelope(_ bytes: Data) throws -> CredentialAttestationEnvelope {
        try sign1(bytes, contentType: contentType)
    }

    /// `envelope`'s rules for a COSE_Sign1 whose protected header names `contentType`. With nil the header may name any
    /// content type or none, which reads the COSE_Sign1 inside identity.arkavo.net's other signed tokens; a token read
    /// that way is not an attestation, and `verify` refuses its claims.
    static func sign1(_ bytes: Data, contentType: String?) throws -> CredentialAttestationEnvelope {
        var reader = CBORReader(bytes: Array(bytes))
        guard var item = try? reader.read(), reader.isAtEnd else { throw CatalogBundleError.attestationEnvelope }
        if case .tag(18, let tagged) = item { item = tagged }
        guard case .array(let items) = item, items.count == 4,
              case .bytes(let protected) = items[0], case .map(let unprotected) = items[1],
              case .bytes(let payload) = items[2], case .bytes(let signature) = items[3],
              !unprotected.contains(where: { label($0.0) == .uint(1) }),
              let header = header(protected: protected, contentType: contentType),
              let signature = CredentialAttestationEnvelope.Signature(algorithm: header.algorithm, bytes: signature) else {
            throw CatalogBundleError.attestationEnvelope
        }
        return CredentialAttestationEnvelope(keyID: Data(header.keyID), protected: Data(protected), payload: Data(payload),
                                             signature: signature)
    }

    /// The attested credential, when `key` signed the envelope, its payload is a passkey credential, and its `iat` is at
    /// most `maxClockSkew` seconds after `now` (whole seconds since 1970). Its `handle` is read from the protected header
    /// only once the signature verifies, and a handle it can't use is dropped rather than refused.
    ///
    /// `key` is the one the key set lists for `envelope.keyID`. Its algorithm decides how the signature is checked, and an
    /// envelope whose protected `alg` is any other algorithm is refused with `.attestationSignature`, as a signature the
    /// key did not make. ML-DSA-87 is pure ML-DSA (FIPS 204) with an empty context.
    ///
    /// Attestation bytes are not unique: high-S signatures (authnz-rs's golden vector is one), ML-DSA's randomized
    /// signatures and non-minimal heads at any level are accepted, so never dedupe or cache by attestation bytes.
    public static func verify(_ envelope: CredentialAttestationEnvelope, key: IdentityKey,
                              now: Int64) throws -> PasskeyCredential {
        try verify(envelope, key: key, now: now, issuer: issuer, relyingPartyID: relyingPartyID)
    }

    /// `verify` for an attestation whose `iss` is `issuer` and whose `rpId` is `relyingPartyID`. The public `verify`
    /// accepts identity.arkavo.net's alone.
    static func verify(_ envelope: CredentialAttestationEnvelope, key: IdentityKey, now: Int64, issuer: String,
                       relyingPartyID: String) throws -> PasskeyCredential {
        guard isSigned(envelope, by: key) else { throw CatalogBundleError.attestationSignature }
        let handle = handle(protectedHeader: Array(envelope.protected))
        guard let credential = credential(payload: Array(envelope.payload), handle: handle, issuer: issuer,
                                          relyingPartyID: relyingPartyID) else {
            throw CatalogBundleError.attestationClaims
        }
        // iat is 0…Int64.max, so iat − 60 cannot overflow where now + 60 could.
        guard credential.issuedAt - maxClockSkew <= now else { throw CatalogBundleError.attestationFromFuture }
        return credential
    }

    /// Whether `key` made the envelope's signature over its protected header and payload. A key whose algorithm is not
    /// the one the protected header names did not.
    static func isSigned(_ envelope: CredentialAttestationEnvelope, by key: IdentityKey) -> Bool {
        let signed = sigStructure(protected: envelope.protected, payload: envelope.payload)
        return switch (envelope.signature, key) {
        case (.es256(let signature), .es256(let key)): key.isValidSignature(signature, for: signed)
        case (.mlDSA87(let signature), .mlDSA87(let key)): key.isValidSignature(signature, for: signed)
        case (.es256, .mlDSA87), (.mlDSA87, .es256): false
        }
    }

    /// `Sig_structure` for COSE_Sign1 with empty external data: `["Signature1", protected, h'', payload]`, the byte strings
    /// exactly as given, with shortest-form heads.
    static func sigStructure(protected: Data, payload: Data) -> Data {
        var structure = Data([0x84, 0x6A])
        structure.append(contentsOf: Array("Signature1".utf8))
        appendByteString(protected, to: &structure)
        structure.append(0x40)
        appendByteString(payload, to: &structure)
        return structure
    }

    private static func appendByteString(_ bytes: Data, to data: inout Data) {
        let count = UInt64(bytes.count)
        let width = count < 24 ? 0 : count <= 0xFF ? 1 : count <= 0xFFFF ? 2 : count <= 0xFFFF_FFFF ? 4 : 8
        let info: UInt8 = switch width {
        case 0: UInt8(count)
        case 1: 24
        case 2: 25
        case 4: 26
        default: 27
        }
        data.append(0x40 | info)
        for index in stride(from: width - 1, through: 0, by: -1) {
            data.append(UInt8(truncatingIfNeeded: count >> UInt64(index * 8)))
        }
        data.append(contentsOf: bytes)
    }

    // MARK: The protected header

    /// A COSE header or key label: an integer or a text string (RFC 9052). Text labels are told apart by their UTF-8 bytes.
    /// The identity key set's entries use it too.
    enum Label: Hashable {
        case uint(UInt64), nint(UInt64), text([UInt8])
    }

    static func label(_ item: CBOR) -> Label? {
        switch item {
        case .uint(let value): .uint(value)
        case .nint(let value): .nint(value)
        case .text(let text): .text(Array(text.utf8))
        default: nil
        }
    }

    /// The alg and kid of a protected header that passes the envelope's rules, or nil. A nil `expectedContentType`
    /// leaves label 3 unread.
    private static func header(protected bytes: [UInt8],
                               contentType expectedContentType: String?) -> (algorithm: IdentityKeyAlgorithm, keyID: [UInt8])? {
        var reader = CBORReader(bytes: bytes)
        guard let item = try? reader.read(), reader.isAtEnd, case .map(let pairs) = item else { return nil }
        var seen = Set<Label>()
        var alg: CBOR?, contentType: CBOR?, kid: CBOR?
        for (key, value) in pairs {
            guard let label = label(key), seen.insert(label).inserted else { return nil }
            switch label {
            case .uint(1): alg = value
            case .uint(2): return nil // crit: the reader understands no extension.
            case .uint(3): contentType = value
            case .uint(4): kid = value
            default: continue
            }
        }
        guard let algorithm = IdentityKeyAlgorithm(cose: alg), case .bytes(let kid)? = kid, !kid.isEmpty else { return nil }
        if let expectedContentType {
            guard case .text(let type)? = contentType, isText(type, expectedContentType) else { return nil }
        }
        return (algorithm, kid)
    }

    /// The handle in a protected header that passed `header(protected:contentType:)`'s rules: label 15 is a map in which the text key
    /// `arkavo_handle` appears once, and its value is text of `CatalogField.isValidHandle`'s shape. Anything else gives
    /// nil and refuses nothing. The map's other keys are ignored.
    private static func handle(protectedHeader bytes: [UInt8]) -> String? {
        var reader = CBORReader(bytes: bytes)
        guard let item = try? reader.read(), case .map(let pairs) = item,
              case .map(let claims)? = pairs.first(where: { label($0.0) == .uint(cwtClaimsLabel) })?.1 else { return nil }
        let values = claims.compactMap { key, value -> CBOR? in
            guard case .text(let name) = key, isText(name, handleClaim) else { return nil }
            return value
        }
        guard values.count == 1, case .text(let handle) = values[0], CatalogField.isValidHandle(handle) else { return nil }
        return handle
    }

    // MARK: The payload

    /// The payload as a credential: a map of exactly the seven text claims, each once, with nothing after it.
    private static func credential(payload: [UInt8], handle: String?, issuer: String,
                                   relyingPartyID: String) -> PasskeyCredential? {
        var reader = CBORReader(bytes: payload)
        guard let item = try? reader.read(), reader.isAtEnd, case .map(let pairs) = item,
              pairs.count == claimNames.count else { return nil }
        var claims: [String: CBOR] = [:]
        for (key, value) in pairs {
            guard case .text(let text) = key, let name = claimNames.first(where: { isText(text, $0) }),
                  claims.updateValue(value, forKey: name) == nil else { return nil }
        }
        guard case .text(let typ)? = claims["typ"], isText(typ, self.typ),
              case .text(let attestedIssuer)? = claims["iss"], isText(attestedIssuer, issuer),
              case .text(let subject)? = claims["sub"], !subject.utf8.isEmpty,
              case .bytes(let credentialID)? = claims["credentialId"], !credentialID.isEmpty,
              let publicKey = publicKey(claims["publicKey"]),
              case .text(let attestedRPID)? = claims["rpId"], isText(attestedRPID, relyingPartyID),
              case .uint(let issuedAt)? = claims["iat"], issuedAt <= UInt64(Int64.max) else { return nil }
        return PasskeyCredential(subject: subject, credentialID: Data(credentialID), publicKey: publicKey,
                                 issuedAt: Int64(issuedAt), handle: handle)
    }

    /// An EC2 P-256 COSE_Key: kty (1) = EC2 (2), crv (−1) = P-256 (1), x (−2) and y (−3) of 32 bytes, each once, on the
    /// curve. All labels must be unique integer or text labels (RFC 9052); other labels are ignored. The identity key
    /// set's EC2 entries use it too.
    static func publicKey(_ item: CBOR?) -> P256.Signing.PublicKey? {
        guard case .map(let pairs)? = item else { return nil }
        var seen = Set<Label>()
        var kty: CBOR?, crv: CBOR?, x: CBOR?, y: CBOR?
        for (key, value) in pairs {
            guard let label = label(key), seen.insert(label).inserted else { return nil }
            switch label {
            case .uint(1): kty = value
            case .nint(0): crv = value
            case .nint(1): x = value
            case .nint(2): y = value
            default: continue
            }
        }
        guard case .uint(2)? = kty, case .uint(1)? = crv, case .bytes(let x)? = x, x.count == 32,
              case .bytes(let y)? = y, y.count == 32 else { return nil }
        // CryptoKit refuses a point that is not on the curve.
        return try? P256.Signing.PublicKey(x963Representation: [0x04] + x + y)
    }

    /// Whether `text` is exactly `expected`, byte for byte (`String ==` would accept canonically equivalent text).
    private static func isText(_ text: String, _ expected: String) -> Bool {
        text.utf8.elementsEqual(expected.utf8)
    }
}

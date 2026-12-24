import CryptoKit
import Foundation

/// The algorithms identity.arkavo.net signs with. The raw value is the COSE `alg`.
public enum IdentityKeyAlgorithm: Int, Sendable, Hashable, CaseIterable {
    /// ECDSA with P-256 and SHA-256.
    case es256 = -7
    /// ML-DSA-87 (FIPS 204): pure ML-DSA with an empty context, never HashML-DSA.
    case mlDSA87 = -50

    /// The algorithm a COSE `alg` item names: the integer −7 or −50. Nil for any other value, and for text.
    init?(cose item: CBOR?) {
        switch item {
        case .nint(6)?: self = .es256
        case .nint(49)?: self = .mlDSA87
        default: return nil
        }
    }
}

/// A key identity.arkavo.net lists in its key set, with the one algorithm it signs with. A signature is checked with
/// the algorithm of the key its kid names, so a key never verifies a signature of another algorithm.
public enum IdentityKey: Sendable {
    case es256(P256.Signing.PublicKey)
    case mlDSA87(MLDSA87.PublicKey)

    /// The size of an ML-DSA-87 public key, in bytes.
    public static let mlDSA87PublicKeyBytes = 2_592
    /// The size of an ML-DSA-87 signature, in bytes.
    public static let mlDSA87SignatureBytes = 4_627

    public var algorithm: IdentityKeyAlgorithm {
        switch self {
        case .es256: .es256
        case .mlDSA87: .mlDSA87
        }
    }
}

public protocol IdentityKeyLookup: Sendable {
    /// The key identity.arkavo.net lists for `keyID`, from a set the caller fetched (`IdentityKeySetParser`) and keeps
    /// fresh; nil when the set does not list it. Answer for exactly this kid: a lookup that offers another key, or the
    /// set's only key, defeats the verifier's choice of key by kid. Whatever it throws reaches the verifier's caller
    /// unchanged.
    func key(for keyID: Data) async throws -> IdentityKey?
}

/// The COSE_KeySet identity.arkavo.net serves at `https://identity.arkavo.net/.well-known/cose-keys`: one CBOR array with nothing after it. An entry is
/// usable when it is a map with no repeated label and a non-empty byte-string kid (2), and is one of two kinds:
///
/// - kty (1) EC2 (2): crv (−1) P-256 (1), and 32-byte x (−2) and y (−3) that are a point on the curve. alg (3) may be
///   left out; when present it must be ES256 (−7).
/// - kty (1) AKP (7): alg (3) ML-DSA-87 (−50), which is required, and a pub (−1) of 2,592 bytes.
///
/// Other labels are ignored. The kid is opaque: it is not compared with the key's thumbprint. Unusable entries, entries
/// of any other kind included, are skipped; a set with no usable entry, or with a kid that two usable entries share, is
/// unusable. The parser sets no size limit: whoever fetches the set bounds it.
public enum IdentityKeySetParser {
    /// kid → key for each usable entry; nil when the set is unusable.
    public static func parse(_ data: Data) -> [Data: IdentityKey]? {
        var reader = CBORReader(bytes: Array(data))
        guard let item = try? reader.read(), reader.isAtEnd, case .array(let entries) = item else { return nil }
        var keys: [Data: IdentityKey] = [:]
        for entry in entries {
            guard let (keyID, key) = usableEntry(entry) else { continue }
            guard keys.updateValue(key, forKey: keyID) == nil else { return nil }
        }
        return keys.isEmpty ? nil : keys
    }

    private static func usableEntry(_ item: CBOR) -> (Data, IdentityKey)? {
        guard case .map(let pairs) = item else { return nil }
        var seen = Set<PasskeyCredentialAttestation.Label>()
        var kty: CBOR?, keyID: CBOR?, alg: CBOR?, pub: CBOR?
        for (key, value) in pairs {
            guard let label = PasskeyCredentialAttestation.label(key), seen.insert(label).inserted else { return nil }
            switch label {
            case .uint(1): kty = value
            case .uint(2): keyID = value
            case .uint(3): alg = value
            case .nint(0): pub = value // −1 is an EC2 key's crv and an AKP key's pub.
            default: continue
            }
        }
        guard case .bytes(let keyID)? = keyID, !keyID.isEmpty else { return nil }
        switch kty {
        case .uint(2)?:
            // An EC2 key listed for another algorithm is not an ES256 key.
            guard alg.map({ IdentityKeyAlgorithm(cose: $0) == .es256 }) ?? true,
                  let key = PasskeyCredentialAttestation.publicKey(item) else { return nil }
            return (Data(keyID), .es256(key))
        case .uint(7)?:
            guard IdentityKeyAlgorithm(cose: alg) == .mlDSA87, case .bytes(let pub)? = pub,
                  pub.count == IdentityKey.mlDSA87PublicKeyBytes,
                  let key = try? MLDSA87.PublicKey(rawRepresentation: pub) else { return nil }
            return (Data(keyID), .mlDSA87(key))
        default: return nil
        }
    }
}

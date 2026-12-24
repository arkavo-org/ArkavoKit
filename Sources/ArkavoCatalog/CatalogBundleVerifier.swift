import Foundation

/// A catalog v2 pointer whose bundle verified: identity.arkavo.net attested the passkey
/// `credentialID` for `pointer.owner`, and that passkey signed `pointer.bytes`. Its `seq` is not checked here.
///
/// `==` compares `handle` too, so the same pointer verified with and without an attested handle is not equal; compare
/// `pointer` to ask whether two are the same pointer.
public struct VerifiedCatalogPointer: Sendable, Equatable {
    public let pointer: CatalogPointer
    public let credentialID: Data
    /// The creator's permanent handle (`alice.arkavo.social`), when the identity service attested one with the passkey.
    /// Nil for an attestation that carries none, as older ones don't, or one this reader can't use.
    public let handle: String?

    /// The handle's username, its first label (`alice`), for display.
    public var username: String? { handle.flatMap(CatalogField.username(ofHandle:)) }
}

/// The trust decision for a creator's catalog v2 bundle. It reads no clock (it is given `now`),
/// logs nothing and compares text as UTF-8 bytes, never with `String ==`.
public enum CatalogBundleVerifier {
    /// Verifies `bundle` for the requested `subject`. The checks run in this order, and the first that fails ends
    /// verification with its own error:
    ///
    /// - the pointer, `/2` or `/1` as `CatalogPointer.decode` reads them (`.pointer`), then its owner against `subject`
    ///   (`.pointerOwner`);
    /// - the attestation's envelope (`.attestationEnvelope`);
    /// - the key `keys` gives for the envelope's kid (`.unknownKey` when it lists none). It is asked for that one kid
    ///   and no other key is tried. Whatever the lookup throws propagates unchanged;
    /// - the attestation's signature, claims and `iat` against `now`, in whole seconds (`.attestationSignature`,
    ///   `.attestationClaims`, `.attestationFromFuture`). The signature is ES256 or ML-DSA-87, whichever the key is; an
    ///   attestation whose protected `alg` is not the key's algorithm is `.attestationSignature`;
    /// - the attested sub against the owner (`.attestationSubject`), then the attested credential id against the
    ///   assertion's (`.credentialID`);
    /// - the assertion over the pointer bytes exactly as the bundle carried them, with the attested credential key, never
    ///   the IdP key (`WebAuthnAssertion.verify`).
    ///
    /// The bundle's JSON (`.malformed`) is `CatalogBundle.decode`'s, before this. The pointer's `issuedAt` is never compared
    /// with the clock, so a pointer issued in the future verifies.
    public static func verify(_ bundle: CatalogBundle, subject: String, keys: any IdentityKeyLookup,
                              now: Int64) async throws -> VerifiedCatalogPointer {
        let pointer = try CatalogPointer.decode(bundle.pointer)
        guard pointer.owner.utf8.elementsEqual(subject.utf8) else { throw CatalogBundleError.pointerOwner }
        let envelope = try PasskeyCredentialAttestation.envelope(bundle.attestation)
        guard let identityKey = try await keys.key(for: envelope.keyID) else { throw CatalogBundleError.unknownKey }
        let credential = try PasskeyCredentialAttestation.verify(envelope, key: identityKey, now: now)
        guard credential.subject.utf8.elementsEqual(pointer.owner.utf8) else {
            throw CatalogBundleError.attestationSubject
        }
        guard credential.credentialID.elementsEqual(bundle.credentialID) else { throw CatalogBundleError.credentialID }
        try WebAuthnAssertion.verify(pointer: pointer.bytes, authenticatorData: bundle.authenticatorData,
                                     clientDataJSON: bundle.clientDataJSON, signature: bundle.signature,
                                     key: credential.publicKey)
        return VerifiedCatalogPointer(pointer: pointer, credentialID: bundle.credentialID, handle: credential.handle)
    }

    /// The reader's rollback rule: a verified pointer whose `seq` is lower than the highest this reader has seen for the
    /// creator is refused. An equal `seq` is the same pointer again.
    public static func checkRollback(_ pointer: VerifiedCatalogPointer, highestSeen: UInt64?) throws(CatalogBundleError) {
        if let highestSeen, pointer.pointer.seq < highestSeen { throw .rollback(highestSeen: highestSeen) }
    }
}

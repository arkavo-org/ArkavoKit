import ArkavoCatalog
import AuthenticationServices
import CryptoKit
import Foundation

/// Signs a catalog pointer with the signed-in account's passkey and attaches the identity service's
/// attestation of that credential.
///
/// One call lists the account's passkeys, prompts once for an assertion over SHA-256(pointer), checks the
/// assertion's user handle, and asks the identity service for the attestation. Every signature carries an
/// attestation asked for at that signature: the identity service mints a new one on each call, and what it
/// attests is read as of that publish, so an earlier answer is never sent again.
public final class CatalogSigner: Sendable {
    /// The sizes of a decoded attestation taken from the identity service; 16,384 bytes is the cap for a reader of an
    /// attestation. It is a COSE_Sign1, which is not parsed here, and its signature alone can be thousands of bytes (an
    /// ML-DSA-87 signature is 4,627).
    static let attestationBytes = 1...16_384

    private let identityURL: URL
    private let transport: PublishingTransport
    private let assertion: CatalogAssertionProvider
    private let log: PublishingLog

    /// - Parameter assertion: The app's passkey sheet, over a window of its own.
    public init(identityURL: URL, transport: PublishingTransport,
                assertion: @escaping CatalogAssertionProvider, log: PublishingLog = .silent) {
        self.identityURL = identityURL
        self.transport = transport
        self.assertion = assertion
        self.log = log
    }

    /// Lists `sub`'s credentials, prompts once, checks the user handle, records nothing itself, and asks the
    /// identity service for the attestation. `onAssertion` runs as soon as the assertion returns and its handle
    /// matches (the seq record hook), before the attestation request. A failed request fails the signature:
    /// nothing earlier stands in for it.
    /// - Parameter token: `sub`'s session token for the attestation request, read once the passkey has answered: a prompt
    ///   can stay open for minutes. What it throws ends the signature.
    public func sign(pointer: Data, sub: String, token: @Sendable () async throws -> String,
                     onAssertion: () -> Void = {}) async throws -> CatalogBundle {
        // The handle is the account UUID's 16 raw bytes; without a UUID there is nothing to check it against.
        guard let handle = Self.userHandle(sub: sub) else { throw CatalogTagError.signingFailed }
        let allowed = try await listCredentials(sub: sub)

        let signed: CatalogAssertion
        do {
            signed = try await assertion(Self.challenge(for: pointer), allowed)
        } catch let error as CatalogTagError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ASAuthorizationError where error.code == .canceled {
            log("Catalog signing: cancelled by the person")
            throw CatalogTagError.signingCancelled
        } catch {
            log("Catalog signing: the passkey sheet failed")
            throw CatalogTagError.signingFailed
        }

        if let userID = signed.userID, !userID.isEmpty, userID != handle {
            log("Catalog signing: the passkey belongs to another account")
            throw CatalogTagError.wrongPasskey
        }
        onAssertion()

        let credential = try await attestation(for: signed.credentialID, token: token())
        do {
            // The attestation was checked as canonical base64url of `attestationBytes` when it was received
            // (`attestation(in:)`); the bundle applies sizes of its own to every value.
            return try CatalogBundle(
                pointer: pointer, credentialID: signed.credentialID, authenticatorData: signed.authenticatorData,
                clientDataJSON: signed.clientDataJSON, signature: signed.signature,
                attestation: Base64URL.decode(credential) ?? Data())
        } catch {
            log("Catalog signing: the assertion is outside the bundle's sizes")
            throw CatalogTagError.signingFailed
        }
    }

    /// The WebAuthn challenge: SHA-256 of the pointer bytes, the raw 32 bytes.
    public static func challenge(for pointer: Data) -> Data {
        Data(SHA256.hash(data: pointer))
    }

    /// A passkey's user handle: the account UUID's 16 raw bytes.
    static func userHandle(sub: String) -> Data? {
        guard let uuid = UUID(uuidString: sub) else { return nil }
        return withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }

    /// The request for an app's `CatalogAssertionProvider` to show.
    /// - Parameter relyingPartyID: The domain the account's passkeys belong to.
    public static func assertionRequest(relyingPartyID: String, challenge: Data, allowedCredentialIDs: [Data])
        -> ASAuthorizationPlatformPublicKeyCredentialAssertionRequest {
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingPartyID)
        let request = provider.createCredentialAssertionRequest(challenge: challenge)
        request.userVerificationPreference = .required
        request.allowedCredentials = allowedCredentialIDs.map {
            ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0)
        }
        return request
    }

    // MARK: - Credential listing

    /// `GET /authenticate?account=<sub>`, the start of a passkey sign-in, so it carries no session token. Its errors are
    /// 500s with plain text.
    private func listCredentials(sub: String) async throws -> [Data] {
        var components = URLComponents(
            url: identityURL.appendingPathComponent("authenticate"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "account", value: sub)]
        guard let url = components?.url else { throw CatalogTagError.identityUnavailable }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let (data, response) = try await send(request, within: .passkeys)
        switch response.statusCode {
        case 200:
            struct Listing: Decodable {
                struct PublicKey: Decodable {
                    struct Credential: Decodable { let type: String; let id: String }
                    let allowCredentials: [Credential]
                }
                let publicKey: PublicKey
            }
            guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else {
                log("Catalog signing: the credential listing has an unusable body")
                throw CatalogTagError.identityUnavailable
            }
            let ids = listing.publicKey.allowCredentials
                .filter { $0.type == "public-key" }
                .compactMap { Base64URL.decode($0.id) }
                .filter { !$0.isEmpty }
            guard !ids.isEmpty else { throw CatalogTagError.signingFailed }
            return ids
        case 500...599:
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            log("Catalog signing: the credential listing was refused")
            switch text {
            case "User Not Found": throw CatalogTagError.notAuthenticated
            case "User Has No Credentials": throw CatalogTagError.signingFailed
            default: throw CatalogTagError.identityUnavailable
            }
        default:
            // The request carries no token, so any other status is the identity service's fault, not the token's.
            log("Catalog signing: the credential listing had an unexpected answer")
            throw CatalogTagError.identityUnavailable
        }
    }

    // MARK: - Attestation

    /// `POST /passkeys/credential-attestation` for the credential that just signed. Asked at every signature and
    /// kept nowhere.
    private func attestation(for credentialID: Data, token: String) async throws -> String {
        var request = URLRequest(url: identityURL.appendingPathComponent("passkeys/credential-attestation"))
        request.httpMethod = "POST"
        request.setValue(token, forHTTPHeaderField: "X-Auth-Token")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Base64url never needs JSON escaping.
        request.httpBody = Data(#"{"credentialId":"\#(Base64URL.encode(credentialID))"}"#.utf8)

        let (data, response) = try await send(request, within: .small)
        switch response.statusCode {
        case 200:
            guard let attestation = Self.attestation(in: data) else {
                log("Catalog signing: the credential attestation has an unusable body")
                throw CatalogTagError.signingFailed
            }
            return attestation
        case 400, 404, 409, 422:
            log("Catalog signing: the credential attestation was refused")
            throw CatalogTagError.passkeyRefused
        case 500...599:
            log("Catalog signing: the identity service couldn't attest the credential")
            throw CatalogTagError.identityUnavailable
        case 401:
            // The caller maps this to "sign in again". The literal keeps a body's text out of the error.
            log("Catalog signing: the credential attestation refused the token")
            throw CatalogTagError.httpFailure(401, "unauthorized")
        default:
            log("Catalog signing: the credential attestation had an unexpected answer")
            throw CatalogTagError.identityUnavailable
        }
    }

    /// The attestation a 200 body carries, as received: `{"attestation":"<text>"}` whose text is canonical
    /// unpadded base64url decoding to `attestationBytes`. nil for any other body.
    static func attestation(in body: Data) -> String? {
        struct Body: Decodable { let attestation: String }
        guard let body = try? JSONDecoder().decode(Body.self, from: body),
              let decoded = Base64URL.decode(body.attestation),
              attestationBytes.contains(decoded.count) else { return nil }
        return body.attestation
    }

    // MARK: - Helpers

    /// A transport failure means the identity service can't be reached; a cancelled task stays cancelled.
    private func send(_ request: URLRequest, within limit: PublishingTransport.Limit) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request, within: limit)
        } catch let error where isCancellation(error) {
            throw CancellationError()
        } catch {
            log("Catalog signing: the identity service is unreachable")
            throw CatalogTagError.identityUnavailable
        }
    }
}

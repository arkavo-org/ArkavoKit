import ArkavoCatalog
import CryptoKit
import Foundation
import OpenTDFKit
import Synchronization

/// The policy a catalog TDF is sealed under. `body` is the policy's `body` object, written into the
/// policy as these exact bytes, so its whole JSON values carry over unchanged. `kasURL` is written into the key access
/// object byte for byte. The seal adds a fresh `uuid` and nothing else.
public struct CatalogTDFPolicy: Equatable, Sendable {
    public let body: Data
    public let kasURL: String

    public init(body: Data, kasURL: String) {
        self.body = body
        self.kasURL = kasURL
    }
}

/// Seals and opens the catalog's small JSON documents as ZTDF: the `/2` envelope and each entry's metadata.
public protocol CatalogTDFSealing: Sendable {
    /// ZTDF archive bytes: fresh policy uuid, policy keys exactly {uuid, body}, the given mimeType (`CatalogEnvelope.mimeType`
    /// or `CatalogEntryMetadata.mimeType`), KAS at
    /// `policy.kasURL`, and the DEK wrapped to that KAS's ML-KEM-1024 key in one `mlkem-wrapped` key access object.
    func seal(_ plaintext: Data, policy: CatalogTDFPolicy, mimeType: String) async throws -> Data
    /// Rewraps through the manifest's KAS with `token` and returns the plaintext. A TDF whose DEK is RSA-OAEP `wrapped`
    /// opens as one that is `mlkem-wrapped` does.
    func open(_ ztdf: Data, token: String) async throws -> Data
    /// Opens many ZTDFs, `mlkem-wrapped` and RSA `wrapped` alike, with one bulk rewrap at the trusted KAS and the
    /// bearer `token`: one slot per input, in order, holding the plaintext, or nil for a TDF that can't be read, names
    /// any other KAS URL (it is left out of the call, so the token never goes out for it), was denied or failed at the
    /// KAS, or didn't decrypt. Throws only when the bulk call, or one of the requests the KAS client splits it into,
    /// fails as a whole, with that error unchanged, or `BulkRewrapError.malformedResponse` when its outcomes can't be
    /// matched to the TDFs sent.
    func openAll(_ ztdfs: [Data], token: String) async throws -> [Data?]
}

/// Why `CatalogTDF` refused before it encrypted anything or sent a request.
public enum CatalogTDFError: Error, Equatable {
    /// `CatalogTDFPolicy.body` is not exactly one JSON object, or the policy it makes is one OpenTDFKit refuses (a body
    /// with neither `dataAttributes` nor `dissem`).
    case invalidPolicy
    /// The type is neither a catalog envelope's nor an entry's metadata's. Only the packaging makes a recording that can be
    /// published.
    case notACatalogDocument
    /// A KAS URL is not on the trusted host (`TrustedKAS`), or is not one Foundation keeps byte for byte:
    /// the policy's, one in a manifest, or one the platform's well-known document advertises.
    case untrustedKAS
    /// The KAS's public key answer is a non-200 (a 5xx excepted: that is an outage and passes through), or not an
    /// ML-KEM-1024 public key with a non-empty `kid`. An RSA, EC or ML-KEM-768 key is refused: a seal never falls back
    /// to RSA.
    case kasPublicKey
}

public enum CatalogTDF {
    /// The `manifest.json` bytes of a ZTDF archive as stored (or the legacy `0.manifest.json`). An archive that
    /// `ProtectedArchiveReader` doesn't read is `RecordingProtectionError.invalidTDFArchive` here too.
    public static func manifestJSON(of ztdf: Data) throws -> Data {
        try CheckedArchive(data: ztdf).manifest(legacy: true)
    }

    /// `manifestJSON(of:)` for an archive on disk, such as a protected recording. Only the manifest entry is read.
    public static func manifestJSON(ofArchiveAt url: URL) throws -> Data {
        try CheckedArchive(url: url).manifest(legacy: true)
    }
}

/// `CatalogTDFSealing` with OpenTDFKit, at the KAS `kas` reaches. Every KAS URL passes `trustedKAS`
/// before `kas` is called: the policy's before a seal fetches the key, and every one in a manifest before an open sends
/// the token. A seal is held to it too, because its KAS comes from a recording's manifest, and a catalog sealed to
/// another KAS would hand that KAS the DEK and could not be opened again.
public struct CatalogTDFSealer: CatalogTDFSealing {
    let kas: any CatalogKASClient
    let trusted: TrustedKAS
    let log: PublishingLog

    public init(kas: any CatalogKASClient, trusted: TrustedKAS, log: PublishingLog = .silent) {
        self.kas = kas
        self.trusted = trusted
        self.log = log
    }

    public func seal(_ plaintext: Data, policy: CatalogTDFPolicy, mimeType: String) async throws -> Data {
        guard [CatalogEnvelope.mimeType, CatalogEntryMetadata.mimeType].contains(mimeType) else {
            throw CatalogTDFError.notACatalogDocument
        }
        let kasURL = try trustedKAS(policy.kasURL)
        let tdfPolicy = try Self.policy(body: policy.body, uuid: UUID())
        let key = try await kas.publicKey(for: kasURL)
        // An `mlkem-wrapped` key access object carrying the key's `kid`, which the KAS needs to find the key.
        // ML-KEM-1024 wraps only a 256-bit DEK, so the payload is AES-256-GCM.
        let configuration = TDFEncryptionConfiguration(
            kas: TDFKasInfo(url: kasURL, publicKeyPEM: key.pem, kid: key.kid, keyType: .mlkem1024),
            policy: tdfPolicy, mimeType: mimeType, keySize: .bits256)
        return try TDFEncryptor().encrypt(plaintext: plaintext, configuration: configuration).container.serializedData()
    }

    public func open(_ ztdf: Data, token: String) async throws -> Data {
        let container = try TDFLoader().load(from: ztdf)
        // Every key access object's, before any request: the token must never reach another host.
        let kasURLs = try container.manifest.encryptionInformation.keyAccess.map { try trustedKAS($0.url) }
        guard let kasURL = kasURLs.first else { throw TDFDecryptError.missingKeyAccess }
        let key = try await kas.rewrap(container.manifest, at: kasURL, token: token)
        return try TDFDecryptor().decrypt(container: container, symmetricKey: key)
    }

    public func openAll(_ ztdfs: [Data], token: String) async throws -> [Data?] {
        // Every key access URL of every TDF is checked before the one call: a TDF with any other URL isn't sent.
        var sendable: [(slot: Int, container: TDFContainer)] = []
        for (slot, ztdf) in ztdfs.enumerated() {
            guard let container = try? TDFLoader().load(from: ztdf) else {
                log("Catalog TDF: one in a bulk open can't be read; it isn't sent")
                continue
            }
            let urls = container.manifest.encryptionInformation.keyAccess.map(\.url)
            guard !urls.isEmpty, urls.allSatisfy({ (try? trustedKAS($0)) != nil }) else { continue }
            sendable.append((slot, container))
        }
        var opened = [Data?](repeating: nil, count: ztdfs.count)
        guard !sendable.isEmpty else { return opened }
        let outcomes = try await kas.rewrapAll(sendable.map(\.container.manifest), token: token)
        guard outcomes.count == sendable.count else {
            // No outcome can be matched to its TDF: the call failed as a whole.
            log("Catalog TDF: the bulk rewrap's outcomes can't be matched to what was sent")
            throw BulkRewrapError.malformedResponse
        }
        // OpenTDFKit sends ML-KEM and RSA TDFs, and ML-KEM ones past the KAS's per-request cap, in separate requests.
        // One that fails as a whole fails the read, as a failed single call does, so Retry reads again rather than
        // its entries showing as unreadable metadata.
        for case .requestFailed(let error) in outcomes {
            log("Catalog TDF: a request of the bulk rewrap failed as a whole")
            throw error
        }
        for ((slot, container), outcome) in zip(sendable, outcomes) {
            guard case .permitted(let key) = outcome,
                  let plaintext = try? TDFDecryptor().decrypt(container: container, symmetricKey: key) else {
                log("Catalog TDF: one in a bulk open didn't open")
                continue
            }
            opened[slot] = plaintext
        }
        return opened
    }

    /// `{"uuid":"<uuid, lowercase>","body":<body>}`, with `body` written as its exact bytes.
    static func policy(body: Data, uuid: UUID) throws -> TDFPolicy {
        // One JSON object and nothing after it, so the body can't add a key beside `uuid` and `body`.
        guard (try? JSONSerialization.jsonObject(with: body)) is [String: Any] else { throw CatalogTDFError.invalidPolicy }
        var json = Data(#"{"uuid":""#.utf8)
        json.append(Data(uuid.uuidString.lowercased().utf8))
        json.append(Data(#"","body":"#.utf8))
        json.append(body)
        json.append(Data("}".utf8))
        do {
            return try TDFPolicy(json: json)
        } catch {
            throw CatalogTDFError.invalidPolicy
        }
    }

    /// `urlString` as a URL, when it is on the trusted host and Foundation keeps it byte for byte (`TDFKasInfo` writes
    /// the URL's `absoluteString`).
    func trustedKAS(_ urlString: String) throws -> URL {
        guard let url = try? trusted.require(urlString), url.absoluteString == urlString else {
            log("Catalog TDF: refused a KAS other than the trusted one")
            throw CatalogTDFError.untrustedKAS
        }
        return url
    }
}

/// A KAS's ML-KEM-1024 public key, which a seal wraps the DEK to in an `mlkem-wrapped` key access object: never an RSA,
/// EC or ML-KEM-768 key.
public struct CatalogKASPublicKey: Equatable, Sendable {
    /// The SubjectPublicKeyInfo PEM, as the KAS sent it.
    public let pem: String
    /// The KAS's id for the key, never empty: the key access object carries it, and the KAS refuses an `mlkem-wrapped`
    /// one without it.
    public let kid: String

    public init(pem: String, kid: String) {
        self.pem = pem
        self.kid = kid
    }
}

/// The KAS calls behind `CatalogTDFSealer`, which has checked every KAS URL with `TrustedKAS` before any of them runs.
/// Tests replace it, so they never touch the network.
public protocol CatalogKASClient: Sendable {
    /// The ML-KEM-1024 public key of the KAS at `kasURL`, and its `kid`. The request carries no token. Any other key,
    /// or one without a `kid`, is `CatalogTDFError.kasPublicKey`.
    func publicKey(for kasURL: URL) async throws -> CatalogKASPublicKey
    /// `manifest`'s DEK, rewrapped by the KAS at `kasURL` with the bearer `token`. A KAS refusal is OpenTDFKit's
    /// `KASRewrapError`, unchanged, so a caller can tell a stale token (`authenticationFailed`) from a denial
    /// (`accessDenied`).
    func rewrap(_ manifest: TDFManifest, at kasURL: URL, token: String) async throws -> SymmetricKey
    /// The DEKs of `manifests`, every one of whose key access URLs is on the trusted host, rewrapped in one bulk call
    /// with the bearer `token`: one `BulkRewrapOutcome` per manifest, in order. A failure of the whole call throws, as
    /// OpenTDFKit's `BulkRewrapError` or a transport error, unchanged.
    func rewrapAll(_ manifests: [TDFManifest], token: String) async throws -> [BulkRewrapOutcome]
}

/// The trusted KAS through OpenTDFKit. Every call finds the KAS in the platform's `/.well-known/opentdf-configuration`
/// (`trustedEndpoints(discovered:)`), and every request goes out on the app's transport, within a limit of its own. At
/// most one successful discovery is kept for the client's life, so keep one client for the app session: a read of the live
/// catalog then costs one rewrap for the envelope and one bulk rewrap for the metadata. Nothing else is kept: the public
/// key is asked for at every seal.
///
/// Every URL `trusted` accepts is on its host at the default port, so the path of the KAS URL a call is given doesn't
/// change where it asks.
public struct OpenTDFCatalogKASClient: CatalogKASClient {
    private let trusted: TrustedKAS
    private let transport: PublishingTransport
    private let wellKnown: @Sendable () async throws -> OpenTDFConfiguration
    private let bulkOptions: BulkRewrapOptions
    private let log: PublishingLog
    private let kept = KeptDiscovery()

    /// - Parameter transport: Sends every request: the well-known document, the public key and the rewraps. It must not
    ///   follow redirects or keep cookies.
    public init(trusted: TrustedKAS, transport: PublishingTransport, bulkOptions: BulkRewrapOptions = BulkRewrapOptions(),
                log: PublishingLog = .silent) {
        self.init(trusted: trusted, transport: transport,
                  wellKnown: { try await Self.fetchWellKnown(of: trusted, over: transport) }, bulkOptions: bulkOptions, log: log)
    }

    /// - Parameter wellKnown: Fetches the platform's well-known document.
    init(trusted: TrustedKAS, transport: PublishingTransport,
         wellKnown: @escaping @Sendable () async throws -> OpenTDFConfiguration,
         bulkOptions: BulkRewrapOptions = BulkRewrapOptions(), log: PublishingLog = .silent) {
        self.trusted = trusted
        self.transport = transport
        self.wellKnown = wellKnown
        self.bulkOptions = bulkOptions
        self.log = log
    }

    /// A client that sends everything over `session`, which must not keep cookies (`makeSession()`).
    public init(trusted: TrustedKAS, session: URLSession, log: PublishingLog = .silent) {
        self.init(trusted: trusted, transport: publishingTransport(over: session), log: log)
    }

    /// The well-known document as OpenTDFKit's function of this name asks for and reads it.
    private static func fetchWellKnown(of trusted: TrustedKAS, over transport: PublishingTransport) async throws -> OpenTDFConfiguration {
        guard let url = URL(string: "\(trusted.platformURL)/.well-known/opentdf-configuration") else {
            throw CatalogTDFError.untrustedKAS
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.send(request, within: .wellKnown)
        guard (200...299).contains(response.statusCode) else { throw KASDiscoveryError.httpError(response.statusCode, "") }
        return try JSONDecoder().decode(OpenTDFConfiguration.self, from: data)
    }

    public func publicKey(for _: URL) async throws -> CatalogKASPublicKey {
        let endpoints = try await discover().endpoints
        guard let url = URL(string: endpoints.publicKeyURL) else { throw CatalogTDFError.untrustedKAS }
        // `trustedEndpoints` resolves only the Connect routes: the PublicKey RPC takes the algorithm in a JSON body.
        var request = URLRequest.http3(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.httpBody = Data(#"{"algorithm":"mlkem:1024"}"#.utf8)

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request, within: .small)
        } catch is PublishingTransport.AnswerTooLarge {
            log("Catalog TDF: the KAS's public key answer is larger than one can be")
            throw CatalogTDFError.kasPublicKey
        }
        guard response.statusCode == 200 else {
            log("Catalog TDF: the KAS refused the public key request")
            // A 5xx is an outage, not a refusal: it passes through as the rewrap's does, and a Retry can succeed.
            if response.statusCode >= 500 { throw KASRewrapError.httpError(response.statusCode, "") }
            throw CatalogTDFError.kasPublicKey
        }
        // Only an ML-KEM-1024 key with a `kid`: a KAS that answers with RSA, EC or ML-KEM-768 can't downgrade the wrap,
        // and there is no RSA fallback. The `kid` check matches the one `TDFEncryptor` makes.
        guard let answer = try? JSONDecoder().decode(PublicKeyAnswer.self, from: data),
              (try? TDFCrypto.loadMLKEM1024PublicKey(fromPEM: answer.publicKey)) != nil,
              let kid = answer.kid, !kid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            log("Catalog TDF: the KAS answered no ML-KEM-1024 key with a kid")
            throw CatalogTDFError.kasPublicKey
        }
        return CatalogKASPublicKey(pem: answer.publicKey, kid: kid)
    }

    public func rewrap(_ manifest: TDFManifest, at _: URL, token: String) async throws -> SymmetricKey {
        let configuration = try await discover().configuration
        let client = try KASRewrapClient(configuration: configuration, oauthToken: token, transport: RewrapTransport(transport))
        return try await client.rewrapAndUnwrapTDF(manifest: manifest)
    }

    public func rewrapAll(_ manifests: [TDFManifest], token: String) async throws -> [BulkRewrapOutcome] {
        // The endpoint the call goes to passed `trusted` in `discover()`, before the token goes anywhere.
        let configuration = try await discover().configuration
        let client = try KASRewrapClient(configuration: configuration, oauthToken: token, transport: RewrapTransport(transport))
        let options = bulkOptions
        return try await Self.splittingOversized(manifests) { part in
            try await client.rewrapAndUnwrapTDFs(part, options: options)
        }
    }

    /// `send(items)`, as one call. A request the client refuses before sending it, as more than its size limit
    /// (`BulkRewrapError.requestTooLarge`) or its policy limit (`.tooManyPolicies`), is split in halves until each part
    /// fits; the outcomes keep `items`' order. One item that doesn't fit, and any other failure, throws.
    static func splittingOversized<Item>(
        _ items: [Item], send: ([Item]) async throws -> [BulkRewrapOutcome]
    ) async throws -> [BulkRewrapOutcome] {
        do {
            return try await send(items)
        } catch let error as BulkRewrapError where items.count > 1 {
            switch error {
            case .requestTooLarge, .tooManyPolicies: break
            default: throw error
            }
            let half = items.count / 2
            let first = try await splittingOversized(Array(items[..<half]), send: send)
            return first + (try await splittingOversized(Array(items[half...]), send: send))
        }
    }

    /// The configuration to build `KASRewrapClient` from, and the endpoints it resolves to. The well-known document is
    /// used when it advertises the Connect routes. A document that is missing, unusable or advertises only REST gives
    /// the Connect routes under the platform's own URL instead. The KAS identity and both endpoints must then pass
    /// `trusted`, or nothing is sent.
    static func trustedEndpoints(
        discovered: Result<OpenTDFConfiguration, any Error>, trusted: TrustedKAS
    ) throws -> (configuration: OpenTDFConfiguration, endpoints: KasEndpoints) {
        var configuration = OpenTDFConfiguration.forKasConnect(trusted.platformURL)
        if case let .success(document) = discovered, (try? KasEndpoints.from(document))?.transport == .connect {
            configuration = document
        }
        let endpoints = try KasEndpoints.from(configuration)
        for url in [configuration.kas?.uri ?? "", endpoints.rewrapURL, endpoints.publicKeyURL] {
            guard (try? trusted.require(url)) != nil else { throw CatalogTDFError.untrustedKAS }
        }
        return (configuration, endpoints)
    }

    /// The trusted endpoints, from the kept discovery or a fresh one. Only a fetched document is kept: without one the
    /// Connect routes under the platform's own URL are used for this call, and the next call asks again.
    private func discover() async throws -> (configuration: OpenTDFConfiguration, endpoints: KasEndpoints) {
        if let endpoints = await kept.endpoints { return endpoints }
        let discovered: Result<OpenTDFConfiguration, any Error>
        do {
            discovered = .success(try await wellKnown())
        } catch {
            discovered = .failure(error)
        }
        let endpoints = try Self.trustedEndpoints(discovered: discovered, trusted: trusted)
        if case .success = discovered { await kept.keep(endpoints) }
        return endpoints
    }

    /// The Connect `PublicKeyResponse`.
    private struct PublicKeyAnswer: Decodable {
        let publicKey: String
        let kid: String?
    }

    /// No redirects, no cookies and no TLS below 1.3.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral.requiringTLS13()
        configuration.timeoutIntervalForRequest = 30
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }
}

extension PublishingTransport.Limit {
    /// The platform's `/.well-known/opentdf-configuration`.
    fileprivate static let wellKnown = Self(bytes: 1_048_576, seconds: 30)
    /// The KAS's answer to one rewrap request: up to about 3 KB for each TDF, of which a request has at most
    /// `BulkRewrapOptions.policyLimit`.
    fileprivate static let rewrap = Self(bytes: 4_194_304, seconds: 120)
}

/// What OpenTDFKit sends the rewrap requests of one call over. The client splits a large call into requests that follow
/// each other; one that gets no answer in time ends the call, which fails with it in any case.
private final class RewrapTransport: KASRewrapTransport {
    private let transport: PublishingTransport
    private let isOver = Mutex(false)

    init(_ transport: PublishingTransport) { self.transport = transport }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard !isOver.withLock({ $0 }) else { throw URLError(.timedOut) }
        do {
            return try await transport.send(request, within: .rewrap)
        } catch let error as URLError where error.code == .timedOut {
            isOver.withLock { $0 = true }
            throw error
        } catch is PublishingTransport.AnswerTooLarge {
            throw KASRewrapError.invalidResponse
        } catch is NonHTTPResponse {
            throw KASRewrapError.invalidResponse
        }
    }
}

/// The one successful discovery an `OpenTDFCatalogKASClient` keeps for its life.
private actor KeptDiscovery {
    private(set) var endpoints: (configuration: OpenTDFConfiguration, endpoints: KasEndpoints)?

    func keep(_ endpoints: (configuration: OpenTDFConfiguration, endpoints: KasEndpoints)) {
        self.endpoints = endpoints
    }
}

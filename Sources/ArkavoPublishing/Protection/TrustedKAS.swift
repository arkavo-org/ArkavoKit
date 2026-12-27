import Foundation

/// Why a key server or a session token isn't used.
public enum KASAccessError: Error, Equatable {
    /// No session token is stored.
    case notAuthenticated
    case sessionExpired
    /// The URL names a key server other than the trusted one.
    case untrustedKAS
}

/// The one key server an app talks to. A `.tdf` is untrusted input, and a request to a key server carries the session
/// token, so every KAS URL a file or a document names is checked here before anything is sent.
public struct TrustedKAS: Equatable, Sendable {
    /// Lowercase, as `platform.example.com`.
    public let host: String

    public init(host: String) {
        self.host = host.lowercased()
    }

    /// `https://<host>`: where the platform's well-known document, the KAS and its decisions are.
    public var platformURL: String { "https://\(host)" }

    /// `urlString` as a URL when it is `https` on the host, at the default port and without user information.
    @discardableResult
    public func require(_ urlString: String) throws(KASAccessError) -> URL {
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == host,
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443
        else { throw .untrustedKAS }
        return url
    }

    /// The session token when it can be sent: there is one, and it hasn't expired. The signature is not verified here.
    public static func requireSessionToken(
        _ token: String?,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws(KASAccessError) -> String {
        guard let token, !token.isEmpty else { throw .notAuthenticated }
        guard CWTSubject.isUnexpired(token, now: now) else { throw .sessionExpired }
        return token
    }
}

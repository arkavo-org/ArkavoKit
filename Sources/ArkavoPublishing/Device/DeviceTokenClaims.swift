import CryptoKit
import Foundation

/// What a device token says of the App Attest key that minted it. Read without verifying the signature: it is the app's
/// own token, and this only decides what the app does next.
public struct DeviceTokenClaims: Equatable, Sendable {
    /// The account the key is bound to.
    public let account: String?
    /// The key's ID exactly as App Attest returned it. Nil when the token isn't a device's.
    public let keyID: String?
    /// SHA-256 of the app's ID, 64 lowercase hex digits; nil when the token names no app.
    public let appIDHash: String?
    /// `production` or `development`; nil when the token names none.
    public let environment: String?

    public init(token: String) {
        let device = CWTSubject.mapClaim("arkavo_npe", fromToken: token) ?? [:]
        func text(_ name: String) -> String? {
            if case .text(let value) = device[name] { value } else { nil }
        }
        account = CWTSubject.textClaim("arkavo_account_id", fromToken: token)
        keyID = text("type") == "device" ? text("device_id") : nil
        appIDHash = text("app_id_hash")
        environment = text("app_env")
    }

    /// Whether `keyID`, bound to `account`, minted this token. A token of an earlier key says nothing of a newer one.
    public func belong(to keyID: String, of account: String) -> Bool {
        self.keyID == keyID && self.account == account
    }

    /// Whether the token names the app `appID`: the team and signing identifier, as `TEAMID.bundle.identifier`.
    public func accept(appID: String) -> Bool { appIDHash == Self.hash(ofAppID: appID) }

    static func hash(ofAppID appID: String) -> String {
        SHA256.hash(data: Data(appID.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

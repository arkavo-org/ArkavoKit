import Foundation

/// The keychain items `ArkavoClient` reads to link an Apple identity and reads
/// and removes when it deletes an account.
///
/// Internal, and a test seam only: `swift test` has no keychain entitlement
/// (every call returns errSecMissingEntitlement, -34018), so tests inject an
/// in-memory store. The app always uses `KeychainCredentialStore`.
@MainActor
protocol AccountCredentialStore {
    /// The shared Arkavo session token (CWT), if any.
    func authenticationToken() -> String?
    /// The shared Arkavo handle saved by `connect`, if any.
    func sharedHandle() -> String?
    func deleteAuthenticationToken()
    /// Saves the shared Arkavo session token.
    func saveAuthenticationToken(_ token: String) throws
    /// Saves the shared Arkavo handle.
    func saveSharedHandle(_ handle: String) throws
    /// The shared handle and the shared DID.
    func deleteSharedHandleAndDID()
    /// The app-local handle and DID pair.
    func deleteIdentityPair()
    /// The Secure Enclave DID key.
    func deleteDIDKey() throws
    /// The stored Apple user id, email and name.
    func deleteAppleAccount()
    /// The App Attest key a registration's preflight attested.
    func saveDeviceAttestKeyID(_ keyID: String) throws
    /// The registrations whose accounts aren't known to exist yet (#109), oldest first; nil when they
    /// can't be read, which is not the same as none.
    func unconfirmedRegistrations() -> [UnconfirmedRegistration]?
    /// Replaces them; none removes the item.
    func saveUnconfirmedRegistrations(_ registrations: [UnconfirmedRegistration])
}

/// `AccountCredentialStore` over `KeychainManager`.
struct KeychainCredentialStore: AccountCredentialStore {
    func authenticationToken() -> String? { KeychainManager.getAuthenticationToken() }
    func sharedHandle() -> String? { KeychainManager.getArkavoHandle() }
    func deleteAuthenticationToken() { KeychainManager.deleteAuthenticationToken() }
    func saveAuthenticationToken(_ token: String) throws { try KeychainManager.saveAuthenticationToken(token) }
    func saveSharedHandle(_ handle: String) throws { try KeychainManager.saveArkavoHandle(handle) }
    func deleteSharedHandleAndDID() { KeychainManager.deleteArkavoCredentials() }
    func deleteIdentityPair() { KeychainManager.deleteIdentityPair() }
    func deleteDIDKey() throws { try KeychainManager.deleteDIDKey() }
    func deleteAppleAccount() { KeychainManager.deleteAppleAccount() }
    func saveDeviceAttestKeyID(_ keyID: String) throws { try KeychainManager.saveDeviceAttestKeyID(keyID) }

    // In the shared access group: the passkey is the relying party's, so another Arkavo app's sign-in
    // must keep it too.
    private static let unconfirmedService = "com.arkavo.webauthn"
    private static let unconfirmedAccount = "unconfirmed_registrations"

    func unconfirmedRegistrations() -> [UnconfirmedRegistration]? {
        let data: Data
        do {
            data = try KeychainManager.load(service: Self.unconfirmedService, account: Self.unconfirmedAccount,
                                            accessGroup: KeychainManager.sharedAccessGroup)
        } catch KeychainManager.KeychainError.itemNotFound {
            return []
        } catch {
            return nil
        }
        return try? JSONDecoder().decode([UnconfirmedRegistration].self, from: data)
    }

    func saveUnconfirmedRegistrations(_ registrations: [UnconfirmedRegistration]) {
        do {
            if registrations.isEmpty {
                try KeychainManager.delete(service: Self.unconfirmedService, account: Self.unconfirmedAccount,
                                           accessGroup: KeychainManager.sharedAccessGroup)
            } else {
                try KeychainManager.save(JSONEncoder().encode(registrations), service: Self.unconfirmedService,
                                         account: Self.unconfirmedAccount, accessGroup: KeychainManager.sharedAccessGroup)
            }
        } catch {
            print("KeychainCredentialStore: unconfirmed registrations not saved: \(ConsoleOutput.describe(error))")
        }
    }
}

extension AccountCredentialStore {
    /// Deletes the stored session token only while it is still `token`, so a newer token another Arkavo app
    /// wrote meanwhile is left alone. Read, compared and deleted with no suspension between, so no other task
    /// in this process writes in between; the keychain has no compare-and-delete, so another process's write
    /// between the read and the delete is still possible (the window is narrowed, not closed). Whether it
    /// deleted.
    @discardableResult
    func deleteAuthenticationToken(ifStill token: String) -> Bool {
        guard authenticationToken() == token else { return false }
        deleteAuthenticationToken()
        return true
    }

    /// Deletes the stored session token only while it is `token`'s account's (`ArkavoClient.isSameAccount`):
    /// a renewed token of that account goes too, another account's stays. Read, compared and deleted with no
    /// suspension between, as `deleteAuthenticationToken(ifStill:)`: atomic within this process only. Whether
    /// it deleted.
    @discardableResult
    func deleteAuthenticationToken(ifSameAccountAs token: String) -> Bool {
        guard let stored = authenticationToken(), ArkavoClient.isSameAccount(stored, token) else { return false }
        deleteAuthenticationToken()
        return true
    }
}

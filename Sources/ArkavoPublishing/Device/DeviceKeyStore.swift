import Foundation
import Security

/// Where the binding key's ID is kept, one per account `sub`.
public struct DeviceKeyStore: Sendable {
    /// The stored key ID. Nil ONLY when there is none; any other failure throws, and a throw means no token and
    /// no new key.
    public var get: @Sendable (_ sub: String) throws -> String?
    /// An upsert.
    public var save: @Sendable (_ keyID: String, _ sub: String) throws -> Void
    /// Succeeds when there is nothing to delete.
    public var delete: @Sendable (_ sub: String) throws -> Void

    public init(get: @escaping @Sendable (_ sub: String) throws -> String?,
                save: @escaping @Sendable (_ keyID: String, _ sub: String) throws -> Void,
                delete: @escaping @Sendable (_ sub: String) throws -> Void) {
        self.get = get
        self.save = save
        self.delete = delete
    }
}

public enum DeviceKeyStoreError: Error, Equatable {
    case status(OSStatus)
    /// An item is there but holds no key ID.
    case unreadableItem
}

extension DeviceKeyStore {
    /// A generic password per `sub` under `service` in the data-protection keychain, `WhenUnlockedThisDeviceOnly`.
    /// - Parameter accessGroup: Nil is the app's own.
    public static func keychain(service: String, accessGroup: String?) -> DeviceKeyStore {
        /// What identifies the item: class, service, account, the data-protection keychain and the access group.
        @Sendable func itemQuery(sub: String) -> [String: Any] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: sub,
                kSecUseDataProtectionKeychain as String: true,
            ]
            if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
            return query
        }
        return DeviceKeyStore(
            get: { sub in
                var query = itemQuery(sub: sub)
                query[kSecReturnData as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                switch status {
                case errSecSuccess:
                    guard let data = item as? Data, let keyID = String(data: data, encoding: .utf8), !keyID.isEmpty else {
                        throw DeviceKeyStoreError.unreadableItem
                    }
                    return keyID
                case errSecItemNotFound:
                    return nil
                default:
                    throw DeviceKeyStoreError.status(status)
                }
            },
            save: { keyID, sub in
                let data = Data(keyID.utf8)
                var item = itemQuery(sub: sub)
                item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                var status = SecItemAdd(item as CFDictionary, nil)
                if status == errSecDuplicateItem {
                    status = SecItemUpdate(
                        itemQuery(sub: sub) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                }
                guard status == errSecSuccess else { throw DeviceKeyStoreError.status(status) }
            },
            delete: { sub in
                let status = SecItemDelete(itemQuery(sub: sub) as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw DeviceKeyStoreError.status(status)
                }
            })
    }
}

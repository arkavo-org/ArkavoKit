import Foundation

/// Where an app keeps this module's small values: the sequence numbers of its catalogs, the creator's audience choice,
/// the ids it published, and the limits on new device keys. `UserDefaultsStorage` keeps them in `UserDefaults`.
///
/// Each value is one property list, which only this module reads: keep the bytes as they are. A value set here has to be
/// kept once `setValue(_:forKey:)` returns, and a value that can't be read is nil. Calls come from any thread.
///
/// **Device-bound values.** The storage given to `DeviceTokenProvider` holds when an account last got a device key and
/// when one was turned down. Those are about this device alone, so that storage has to keep them on this device only:
/// out of its backups and out of anything that syncs. The values of the other stores may move to another device.
public protocol PublishingStorage: Sendable {
    func value(forKey key: String) -> Data?
    /// Keeps `value` under `key`; nil removes what is there.
    func setValue(_ value: Data?, forKey key: String)
}

extension PublishingStorage {
    /// The property list object kept under `key`.
    func object(forKey key: String) -> Any? {
        value(forKey: key).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) }
    }

    func dictionary(forKey key: String) -> [String: Any] {
        object(forKey: key) as? [String: Any] ?? [:]
    }

    func setObject(_ object: Any?, forKey key: String) {
        setValue(object.flatMap { try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0) },
                 forKey: key)
    }
}

/// Keeps each value in `UserDefaults` as the property list object it is, not as its bytes.
public struct UserDefaultsStorage: PublishingStorage, @unchecked Sendable {
    // `UserDefaults` is safe to use from any thread; the compiler isn't told so.
    let defaults: UserDefaults

    public init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func value(forKey key: String) -> Data? {
        defaults.object(forKey: key).flatMap {
            try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0)
        }
    }

    public func setValue(_ value: Data?, forKey key: String) {
        guard let value, let object = try? PropertyListSerialization.propertyList(from: value, format: nil) else {
            return defaults.removeObject(forKey: key)
        }
        defaults.set(object, forKey: key)
    }
}

extension PublishingStorage where Self == UserDefaultsStorage {
    public static func userDefaults(_ defaults: UserDefaults) -> UserDefaultsStorage { UserDefaultsStorage(defaults) }
}

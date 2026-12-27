import ArkavoCatalog
import Foundation

/// The public keys the identity service signs passkey attestations with, from `/.well-known/cose-keys`. The set is
/// fetched when a key is first needed, with no token, and kept for ten minutes, so keep one for the app session.
///
/// A key the kept set doesn't list is looked for in a fresh one, at most once a minute. Only a set fetched for that very
/// key says that it isn't listed: another may be older than the key, so within that minute the lookup throws. Callers at
/// the same time share one request. A set that can't be fetched or read throws, and one that is too old is never used in
/// its place: the caller can't tell then whether the key is listed.
public actor IdentityKeySet: IdentityKeyLookup {
    /// Whether the key is listed can't be told now: the identity service gave no usable key set, or gave one for another
    /// key moments ago. A retry can succeed.
    public struct Unavailable: Error, Equatable {
        public init() {}
    }

    static let maximumAge: TimeInterval = 600
    static let refetchInterval: TimeInterval = 60
    static let maximumBytes = 65_536
    static let requestTimeout: TimeInterval = 10

    private struct KeySet {
        let keys: [Data: IdentityKey]
        let fetched: Date
        /// The key it was fetched for.
        let sought: Data

        /// nil when `keyID` isn't listed.
        func key(for keyID: Data) throws -> IdentityKey? {
            if let key = keys[keyID] { return key }
            guard sought == keyID else { throw Unavailable() }
            return nil
        }
    }

    private let url: URL
    private let transport: PublishingTransport
    private let now: @Sendable () -> Date
    private var kept: KeySet?
    private var fetching: Task<KeySet, any Error>?

    public init(identityURL: URL, transport: PublishingTransport,
                now: @escaping @Sendable () -> Date = { Date() }) {
        url = identityURL.appendingPathComponent(".well-known/cose-keys")
        self.transport = transport
        self.now = now
    }

    public func key(for keyID: Data) async throws -> IdentityKey? {
        if let kept {
            let age = now().timeIntervalSince(kept.fetched)
            if (0..<Self.maximumAge).contains(age) {
                if let key = kept.keys[keyID] { return key }
                if age < Self.refetchInterval { return try kept.key(for: keyID) }
            }
        }
        return try await fetch(for: keyID).key(for: keyID)
    }

    /// The running fetch, or a new one. It runs in a task of its own: a cancelled caller doesn't end it for the others.
    private func fetch(for keyID: Data) async throws -> KeySet {
        if let fetching { return try await fetching.value }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = Self.requestTimeout
        let (transport, now) = (transport, now)
        let task = Task { [request] in
            let fetched = now()
            let limit = PublishingTransport.Limit(bytes: Self.maximumBytes, seconds: PublishingTransport.Limit.small.seconds)
            guard let (data, response) = try? await transport.send(request, within: limit), response.statusCode == 200,
                  let keys = IdentityKeySetParser.parse(data) else { throw Unavailable() }
            return KeySet(keys: keys, fetched: fetched, sought: keyID)
        }
        fetching = task
        defer { fetching = nil }
        let set = try await task.value
        kept = set
        return set
    }
}

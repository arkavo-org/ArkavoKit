import Foundation

/// The `critical` list of a JSON object that may carry keys a reader doesn't know: an array of different strings, each a
/// key the object has, that a reader must understand to read the object at all. It never names itself.
///
/// It holds only keys the reader understands, since any other stops the reading. Written, it is sorted, and left out when
/// it names nothing.
struct CriticalKeys: Sendable, Equatable {
    static let key: StrictJSON.Key = "critical"

    enum Fault: Error, Equatable {
        /// Not a list of that form.
        case malformed
        /// The key at this position is not one the reader understands.
        case unknown(Int)
    }

    private var keys: Set<StrictJSON.Key> = []

    init() {}

    /// Reads `object`'s list: its whole form first, then whether each key is `understood`. `required` keys may not be
    /// named, since every reader understands them.
    init(_ object: [StrictJSON.Key: StrictJSON], understood: Set<StrictJSON.Key>,
         required: Set<StrictJSON.Key> = []) throws(Fault) {
        guard let value = object[Self.key] else { return }
        guard let items = value.array else { throw .malformed }
        var names: [StrictJSON.Key] = []
        for item in items {
            guard let name = item.string.map({ StrictJSON.Key($0) }), name != Self.key, object[name] != nil,
                  !required.contains(name) else { throw .malformed }
            names.append(name)
        }
        keys = Set(names)
        guard keys.count == names.count else { throw .malformed }
        if let index = names.firstIndex(where: { !understood.contains($0) }) { throw .unknown(index) }
    }

    /// For a key the object no longer has.
    mutating func remove(_ key: StrictJSON.Key) {
        keys.remove(key)
    }

    var json: CanonicalJSON? {
        keys.isEmpty ? nil : CanonicalJSON(.array(keys.sorted(by: StrictJSON.Key.precedes).map { .string($0.string) }))
    }
}

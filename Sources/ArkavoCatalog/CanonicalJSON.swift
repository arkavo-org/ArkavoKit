import Foundation

/// One JSON value as its canonical text: objects with their keys sorted by UTF-8 bytes, no whitespace, numbers as they
/// were written, and strings escaping only `"`, `\` and the C0 controls (`\b \f \n \r \t`, else `\u00xx`). That is what
/// `JSONEncoder` writes with sorted keys and unescaped slashes.
///
/// It is how a reader keeps a value it does not understand. The canonical text is never longer than the text it was
/// parsed from, and `StrictJSON.parse` reads the same value back. It prints and reflects as a fixed text, so no value
/// reaches a log.
struct CanonicalJSON: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private(set) var bytes: [UInt8] = []

    init(_ value: StrictJSON) {
        append(value)
    }

    init(object members: [StrictJSON.Key: CanonicalJSON]) {
        appendObject(members) { $0.bytes.append(contentsOf: $1.bytes) }
    }

    init(array elements: [CanonicalJSON]) {
        appendArray(elements) { $0.bytes.append(contentsOf: $1.bytes) }
    }

    var description: String { "Canonical JSON value" }
    var debugDescription: String { "Canonical JSON value" }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    private mutating func append(_ value: StrictJSON) {
        switch value {
        case .object(let members): appendObject(members) { $0.append($1) }
        case .array(let elements): appendArray(elements) { $0.append($1) }
        case .string(let text): appendString(text.utf8)
        case .number(let text): bytes.append(contentsOf: text.utf8)
        case .bool(let value): bytes.append(contentsOf: (value ? "true" : "false").utf8)
        case .null: bytes.append(contentsOf: "null".utf8)
        }
    }

    private mutating func appendObject<Value>(_ members: [StrictJSON.Key: Value],
                                              _ append: (inout CanonicalJSON, Value) -> Void) {
        bytes.append(UInt8(ascii: "{"))
        for (index, member) in members.sorted(by: { StrictJSON.Key.precedes($0.key, $1.key) }).enumerated() {
            if index > 0 { bytes.append(UInt8(ascii: ",")) }
            appendString(member.key.bytes)
            bytes.append(UInt8(ascii: ":"))
            append(&self, member.value)
        }
        bytes.append(UInt8(ascii: "}"))
    }

    private mutating func appendArray<Value>(_ elements: [Value], _ append: (inout CanonicalJSON, Value) -> Void) {
        bytes.append(UInt8(ascii: "["))
        for (index, element) in elements.enumerated() {
            if index > 0 { bytes.append(UInt8(ascii: ",")) }
            append(&self, element)
        }
        bytes.append(UInt8(ascii: "]"))
    }

    private mutating func appendString(_ utf8: some Sequence<UInt8>) {
        let backslash = UInt8(ascii: "\\")
        bytes.append(UInt8(ascii: "\""))
        for byte in utf8 {
            switch byte {
            case UInt8(ascii: "\""), backslash: bytes.append(contentsOf: [backslash, byte])
            case 0x08: bytes.append(contentsOf: [backslash, UInt8(ascii: "b")])
            case 0x09: bytes.append(contentsOf: [backslash, UInt8(ascii: "t")])
            case 0x0A: bytes.append(contentsOf: [backslash, UInt8(ascii: "n")])
            case 0x0C: bytes.append(contentsOf: [backslash, UInt8(ascii: "f")])
            case 0x0D: bytes.append(contentsOf: [backslash, UInt8(ascii: "r")])
            case 0x00..<0x20:
                let digits = Array("0123456789abcdef".utf8)
                bytes.append(backslash)
                bytes.append(contentsOf: "u00".utf8)
                bytes.append(contentsOf: [digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]])
            default: bytes.append(byte)
            }
        }
        bytes.append(UInt8(ascii: "\""))
    }
}

/// The members of a JSON object that a reader keeps without understanding them.
typealias UnknownMembers = [StrictJSON.Key: CanonicalJSON]

extension UnknownMembers {
    /// `object`'s members except the `known` ones.
    init(_ object: [StrictJSON.Key: StrictJSON], except known: Set<StrictJSON.Key>) {
        self = object.filter { !known.contains($0.key) }.mapValues(CanonicalJSON.init)
    }

    /// The keys, sorted by their UTF-8 bytes.
    var names: [String] {
        keys.sorted(by: StrictJSON.Key.precedes).map(\.string)
    }
}

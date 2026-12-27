import Foundation

/// Reads claims of an Arkavo CWT bearer token (unpadded base64url; CBOR tag 61 → COSE_Sign1 tag 18 → 4-array whose
/// third element is the claims-map byte string). The signature is NOT verified here: the server is the verifier, and
/// this only decides what the app asks for next.
public enum CWTSubject {
    /// The account the token names (key 2).
    public static func sub(fromToken token: String) -> String? {
        textClaim(2, fromToken: token)
    }

    /// RFC 8392 `exp` (key 4). Missing or unreadable exp is treated as expired.
    public static func isUnexpired(_ token: String, now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        guard let exp = uintClaim(4, fromToken: token) else { return false }
        return now < 0 || exp > UInt64(now)
    }

    /// The strings of the text-keyed claim `arkavo_entitlements`, a CBOR array of text strings. Nil when the claim is
    /// absent, is not an array, or holds anything but text; an empty array is `[]`.
    static func entitlements(fromToken token: String) -> [String]? {
        walkClaims(token, matchText: { reader, key in
            guard key == "arkavo_entitlements" else { return nil }
            return reader.readTextArray()
        })
    }

    /// The text-keyed claim `name` when its value is text; nil when it is absent or anything else.
    static func textClaim(_ name: String, fromToken token: String) -> String? {
        walkClaims(token, matchText: { reader, key in
            key == name ? reader.readTextString() : nil
        })
    }

    /// A member of a map claim.
    enum ClaimValue: Equatable, Sendable {
        case text(String)
        case bool(Bool)
    }

    /// The members of the text-keyed claim `name`, a map, whose keys are text and whose values are text or a boolean.
    /// Members of any other type are left out. Nil when the claim is absent, isn't a map or can't be read through.
    static func mapClaim(_ name: String, fromToken token: String) -> [String: ClaimValue]? {
        walkClaims(token, matchText: { reader, key in
            guard key == name, let pairs = reader.readMapHeader() else { return nil }
            var members: [String: ClaimValue] = [:]
            for _ in 0..<pairs {
                let keyIndex = reader.i
                let member = reader.readTextString()
                if member == nil {
                    reader.i = keyIndex
                    guard reader.skipItem() else { return nil }
                }
                let valueIndex = reader.i
                if let member, let text = reader.readTextString() {
                    members[member] = .text(text)
                    continue
                }
                reader.i = valueIndex
                if let member, let flag = reader.readBool() {
                    members[member] = .bool(flag)
                    continue
                }
                reader.i = valueIndex
                guard reader.skipItem() else { return nil }
            }
            return members
        })
    }

    private static func textClaim(_ want: UInt64, fromToken token: String) -> String? {
        walkClaims(token) { reader, key in
            if key == want { return reader.readTextString() }
            return nil
        }
    }

    private static func uintClaim(_ want: UInt64, fromToken token: String) -> UInt64? {
        walkClaims(token) { reader, key in
            if key == want { return reader.readUInt() }
            return nil
        }
    }

    /// How a walk of the claims map ended.
    private enum Walk<T> {
        /// A matcher took a claim.
        case hit(T)
        /// Every claim was read and none was taken.
        case finished
        /// The token, its COSE structure or a claim couldn't be read, so the claims after it weren't offered.
        case aborted
    }

    /// The claim a matcher takes; nil when none does or the walk couldn't finish (`walk`).
    private static func walkClaims<T>(
        _ token: String,
        match: (inout Reader, UInt64) -> T? = { _, _ in nil },
        matchText: (inout Reader, String) -> T? = { _, _ in nil }
    ) -> T? {
        if case .hit(let value) = walk(token, match: match, matchText: matchText) { return value }
        return nil
    }

    /// Walks the claims map, offering each claim to `match` (an unsigned-integer key) or to `matchText` (a text
    /// key), with the reader at the value. A claim no matcher takes is skipped; `matchText` rewinds to the value
    /// first, so it may read a value of the wrong shape and answer nil.
    private static func walk<T>(
        _ token: String,
        match: (inout Reader, UInt64) -> T? = { _, _ in nil },
        matchText: (inout Reader, String) -> T? = { _, _ in nil }
    ) -> Walk<T> {
        var b64 = token.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return .aborted }
        var r = Reader(bytes: [UInt8](data))
        r.skipTag(61); r.skipTag(18)
        guard let arrayCount = r.readArrayHeader(), arrayCount == 4,
              r.skipItem(),
              r.skipItem(),
              let claims = r.readByteString()
        else { return .aborted }
        var c = Reader(bytes: claims)
        guard let pairs = c.readMapHeader() else { return .aborted }
        for _ in 0..<pairs {
            let savedIndex = c.i
            if let key = c.readUInt() {
                let valueIndex = c.i
                if let hit = match(&c, key) { return .hit(hit) }
                c.i = valueIndex
                guard c.skipItem() else { return .aborted }
            } else {
                c.i = savedIndex
                if let key = c.readTextString() {
                    let valueIndex = c.i
                    if let hit = matchText(&c, key) { return .hit(hit) }
                    c.i = valueIndex
                    guard c.skipItem() else { return .aborted }
                } else {
                    c.i = savedIndex
                    guard c.skipItem() else { return .aborted }
                    guard c.skipItem() else { return .aborted }
                }
            }
        }
        return .finished
    }

    private struct Reader {
        var bytes: [UInt8]; var i = 0
        mutating func next() -> UInt8? {
            guard i < bytes.count else { return nil }; defer { i += 1 }; return bytes[i]
        }
        /// Reads a CBOR head; returns (majorType, argumentValue).
        mutating func readHead() -> (UInt8, UInt64)? {
            guard let b = next() else { return nil }
            let major = b >> 5, info = b & 0x1F
            switch info {
            case 0...23: return (major, UInt64(info))
            case 24...27:
                let n = 1 << (Int(info) - 24)
                var v: UInt64 = 0
                for _ in 0..<n { guard let x = next() else { return nil }; v = v << 8 | UInt64(x) }
                return (major, v)
            default: return nil
            }
        }
        mutating func skipTag(_ tag: UInt64) {
            let save = i
            if let (m, v) = readHead(), m == 6, v == tag { return }
            i = save
        }
        /// Bytes remaining after the cursor, as UInt64 (safe: `i <= bytes.count` always holds).
        private var remaining: UInt64 { UInt64(bytes.count) - UInt64(i) }
        mutating func readArrayHeader() -> Int? {
            // A count can't exceed the remaining bytes (each item is ≥1 byte);
            // validate as UInt64 before narrowing so an 8-byte count can't trap.
            guard let (m, v) = readHead(), m == 4, v <= remaining else { return nil }
            return Int(v)
        }
        mutating func readMapHeader() -> Int? {
            guard let (m, v) = readHead(), m == 5, v <= remaining else { return nil }
            return Int(v)
        }
        mutating func readByteString() -> [UInt8]? {
            // Bounds-check the UInt64 length against the buffer before narrowing to Int.
            guard let (m, v) = readHead(), m == 2, v <= remaining else { return nil }
            let n = Int(v); defer { i += n }
            return Array(bytes[i..<i + n])
        }
        mutating func readTextString() -> String? {
            guard let (m, v) = readHead(), m == 3, v <= remaining else { return nil }
            let n = Int(v); defer { i += n }
            return String(bytes: bytes[i..<i + n], encoding: .utf8)
        }
        /// An array whose every element is a text string; nil for anything else. The cursor is left wherever
        /// the failure stopped, so the caller rewinds.
        mutating func readTextArray() -> [String]? {
            guard let count = readArrayHeader() else { return nil }
            var strings: [String] = []
            for _ in 0..<count {
                guard let string = readTextString() else { return nil }
                strings.append(string)
            }
            return strings
        }
        /// CBOR `false` (0xF4) or `true` (0xF5); nil for anything else.
        mutating func readBool() -> Bool? {
            switch next() {
            case 0xF4: false
            case 0xF5: true
            default: nil
            }
        }
        mutating func readUInt() -> UInt64? {
            guard let (m, v) = readHead(), m == 0 else { return nil }; return v
        }
        /// Skips one complete data item (recursively for containers).
        @discardableResult
        mutating func skipItem() -> Bool {
            guard let (m, v) = readHead() else { return false }
            switch m {
            case 0, 1, 7: return true
            case 2, 3:
                // Validate the UInt64 length before narrowing so an 8-byte length can't trap.
                guard v <= remaining else { return false }
                i += Int(v); return true
            case 4:
                // `0..<v` over UInt64 can't overflow; each skipItem advances/bounds-checks.
                for _ in 0..<v { guard skipItem() else { return false } }
                return true
            case 5:
                // Skip key+value per pair without forming `v * 2` (which would trap on overflow).
                var remainingPairs = v
                while remainingPairs > 0 {
                    guard skipItem(), skipItem() else { return false }
                    remainingPairs -= 1
                }
                return true
            case 6: return skipItem()
            default: return false
            }
        }
    }
}

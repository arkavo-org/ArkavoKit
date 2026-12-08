import Foundation

/// What a console line may say about an error: its type and case, with any integer code in the case's payload, or its
/// domain and code. Never its description, which can carry a server's answer or an account identifier.
/// (ArkavoSocial keeps an identical copy for the targets that don't depend on ArkavoMedia.)
package enum ConsoleOutput {
    /// `ArkavoError.authenticationFailed`, `AppleLinkError.serverError(503)`, `RTMPError.notConnected`,
    /// `NSURLErrorDomain -1009`.
    package static func describe(_ error: any Error) -> String {
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            if let payload = mirror.children.first, let label = payload.label {
                let codes = integers(in: payload.value)
                return codes.isEmpty ? "\(type(of: error)).\(label)" : "\(type(of: error)).\(label)(\(codes.joined(separator: ", ")))"
            }
            // A case without a payload prints as its name, unless the type supplies its own description.
            if !hasOwnDescription(error) {
                return "\(type(of: error)).\(String(describing: error))"
            }
            return "\(type(of: error)) \((error as NSError).code)"
        }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }

    /// `describe(_:)`, or "none" without an error.
    package static func describe(_ error: (any Error)?) -> String {
        error.map { describe($0) } ?? "none"
    }

    /// Whether `value`'s own type describes itself. Checked on its metatype: every error value bridges to an
    /// `NSError`, which does.
    private static func hasOwnDescription(_ value: any Error) -> Bool {
        let concrete = type(of: value)
        return concrete is any CustomStringConvertible.Type || concrete is any CustomDebugStringConvertible.Type
    }

    /// The integers in an enum case's payload: the value itself, or a tuple's integer elements.
    private static func integers(in value: Any) -> [String] {
        if let code = integer(value) { return [code] }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .tuple else { return [] }
        return mirror.children.compactMap { integer($0.value) }
    }

    private static func integer(_ value: Any) -> String? {
        if let integer = value as? any BinaryInteger { return "\(integer)" }
        if let raw = value as? any RawRepresentable, let integer = raw.rawValue as? any BinaryInteger { return "\(integer)" }
        return nil
    }
}

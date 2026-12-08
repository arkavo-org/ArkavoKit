import Foundation

/// What a console line may say about an error: its type and case, with any integer code in the case's payload, or its
/// domain and code. Never its description, which can carry a server's answer or an account identifier.
/// (ArkavoMedia keeps an identical copy for the targets that don't depend on ArkavoSocial.)
package enum ConsoleOutput {
    /// `ArkavoError.authenticationFailed`, `AppleLinkError.serverError(503)`, `NSURLErrorDomain -1009`.
    package static func describe(_ error: any Error) -> String {
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum, let payload = mirror.children.first, let label = payload.label {
            let codes = integers(in: payload.value)
            return codes.isEmpty ? "\(type(of: error)).\(label)" : "\(type(of: error)).\(label)(\(codes.joined(separator: ", ")))"
        }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }

    /// `describe(_:)`, or "none" without an error.
    package static func describe(_ error: (any Error)?) -> String {
        error.map { describe($0) } ?? "none"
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

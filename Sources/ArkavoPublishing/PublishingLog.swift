/// Where this module reports what it did. The app passes one in and decides where the lines go.
///
/// A message is always fixed text: `StaticString` keeps an account, a title, a token, a hash and a server's words out
/// of every line.
public struct PublishingLog: Sendable {
    private let write: @Sendable (StaticString) -> Void

    public init(_ write: @escaping @Sendable (StaticString) -> Void) {
        self.write = write
    }

    /// Writes nothing.
    public static let silent = PublishingLog { _ in }

    func callAsFunction(_ message: StaticString) {
        write(message)
    }
}

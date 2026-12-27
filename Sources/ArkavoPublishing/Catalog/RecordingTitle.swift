import ArkavoCatalog
import Foundation

/// A title the creator gives a listed recording (`IrohPublisher.rename(contentID:title:for:phase:)`), as an app shows it and
/// a catalog entry carries it: one line, trimmed, never empty, with no control character or bidi override, at most 200
/// characters and `CatalogField.maxTitleBytes`.
public struct RecordingTitle: Equatable, Sendable {
    public let text: String

    /// Nil when nothing readable is left of `raw`.
    public init?(_ raw: String) {
        let text = Self.fieldText(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.contains(where: {
            !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint
        }) else { return nil }
        self.text = text
    }

    /// What a text field keeps of what is typed or pasted: line breaks become spaces, and the rest follows the title's
    /// rules, so the field never shows more than is saved. Spaces around the text stay while it is typed.
    public static func fieldText(_ raw: String) -> String {
        let line = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: " ")
        let kept = String(String.UnicodeScalarView(line.unicodeScalars.filter { !isControl($0) }))
        return CatalogField.truncatedTitle(String(kept.prefix(200))) ?? ""
    }

    /// Unicode general category Cc, plus the bidi overrides and isolates (U+202A–U+202E, U+2066–U+2069), which could make
    /// a title read as another one. Not all of Cf: that includes the zero-width joiner in an emoji of several people.
    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control
            || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }
}

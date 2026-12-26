import Foundation
import Testing
@testable import ArkavoCatalog

struct CanonicalJSONTests {
    /// Every ASCII character, and some that a writer might escape or normalize, as `JSONEncoder` writes them.
    @Test func stringsAreWrittenAsJSONEncoderWritesThem() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let texts = (0..<0x80).map { "a\(Character(Unicode.Scalar(UInt8($0))))b" }
            + ["", "é", "e\u{301}", "\u{85}\u{2028}\u{2029}", "\u{FEFF}", "🎥", "</script>"]
        for text in texts {
            let canonical = Data(CanonicalJSON(.string(text)).bytes)
            #expect(try canonical == encoder.encode(text), "\(text.unicodeScalars.map(\.value))")
            #expect(StrictJSON.parse(canonical) == .string(text))
            #expect(try Data(CanonicalJSON(.object([StrictJSON.Key(text): .null])).bytes) == encoder.encode([text: Int?.none]))
        }
    }

    /// The text is the shortest form of what was parsed: never longer, the same value, and the same again.
    @Test(arguments: [
        (#" { "b" : [ 1.0 , -0 , 1E+05 ] , "a" : { } , "" : [ ] , "é" : "\u00e9\/" } "#, #"{"":[],"a":{},"b":[1.0,-0,1E+05],"é":"é/"}"#),
        (#"{"\u0061b":1,"a":2,"B":3}"#, #"{"B":3,"a":2,"ab":1}"#), ("true", "true"), (" null ", "null"),
    ])
    func aParsedValueIsWrittenInItsShortestForm(_ text: String, _ canonical: String) throws {
        let value = try #require(StrictJSON.parse(Data(text.utf8)))
        let written = CanonicalJSON(value)
        #expect(String(decoding: written.bytes, as: UTF8.self) == canonical)
        #expect(StrictJSON.parse(Data(written.bytes)) == value)
        #expect(written.bytes.count <= text.utf8.count)
    }

    @Test func itPrintsAsAFixedText() {
        let value = CanonicalJSON(.string("secret"))
        #expect("\(value) \(String(reflecting: value))" == "Canonical JSON value Canonical JSON value")
        #expect(Mirror(reflecting: value).children.isEmpty)
    }
}

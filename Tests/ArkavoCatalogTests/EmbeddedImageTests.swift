import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ArkavoCatalog

struct EmbeddedImageTests {
    typealias Fixture = JPEGFixture

    static func error(_ jpeg: Data) -> EmbeddedImageError? {
        do {
            _ = try EmbeddedImage(jpeg: jpeg)
            return nil
        } catch {
            return error
        }
    }

    // MARK: What passes

    @Test func theSizeComesFromTheFrameHeader() throws {
        let image = try EmbeddedImage(jpeg: Fixture.jpeg(1_500, 300))
        #expect(image.type == "image/jpeg")
        #expect(image.width == 1_500)
        #expect(image.height == 300)
        #expect(image.data == Fixture.jpeg(1_500, 300))
        #expect(image.unknownKeys.isEmpty)
    }

    @Test(arguments: [0xC0, 0xC1, 0xC2] as [UInt8], [1, 3] as [UInt8])
    func oneHuffmanFrameOfOneOrThreeComponentsPasses(_ marker: UInt8, _ components: UInt8) throws {
        let ids = Array(1...components)
        let scans = marker == 0xC2 ? [Fixture.scanHeader(ids, 0, 0)] + ids.map { Fixture.scanHeader([$0], 1, 63) } : [Fixture.scanHeader(ids)]
        #expect(Self.error(Fixture.jpeg(marker: marker, components: components, scans: scans)) == nil)
    }

    /// JFIF, Adobe, and a scan for each component with its own tables and restart interval.
    @Test func theAllowedSegmentsPass() {
        let scan = { Fixture.restartInterval + Fixture.huffman + Fixture.scanHeader([$0]) + Fixture.scanData }
        let body = Fixture.jfif + Fixture.adobe + Fixture.quantization + Fixture.frame(64, 64) + scan(1) + scan(2) + scan(3)
        #expect(Self.error(Data([0xFF, 0xD8] + body + [0xFF, 0xD9])) == nil)
        #expect(Self.error(Fixture.jpeg(segments: [])) == nil)
    }

    // MARK: What is refused

    @Test func otherFormatsAreNotJPEG() {
        for bytes in [[], [0xFF], [0x89, 0x50, 0x4E, 0x47], [0xD8, 0xFF], Array("GIF89a".utf8)] as [[UInt8]] {
            #expect(Self.error(Data(bytes)) == .notJPEG)
        }
    }

    /// Cut anywhere after SOI, the file no longer has an end.
    @Test func aTruncatedFileIsMalformed() {
        let file = Fixture.jpeg(segments: [Fixture.jfif, Fixture.exif])
        for count in 2..<file.count {
            #expect(Self.error(file.prefix(count)) == .malformedJPEG, "\(count) bytes")
        }
    }

    @Test func aFileThatDoesNotWalkIsMalformed() {
        let scan = Fixture.scanHeader() + Fixture.scanData
        let frame = Fixture.frame(8, 8)
        let files: [(String, [UInt8])] = [
            ("nothing between SOI and EOI", []),
            ("no scan", frame),
            ("no frame", scan),
            ("a scan before the frame", scan + frame),
            ("bytes between segments", frame + [0x00] + scan),
            ("a segment of length 1", [0xFF, 0xE0, 0x00, 0x01] + frame + scan),
            ("a second SOI", [0xFF, 0xD8] + frame + scan),
            ("a restart marker outside a scan", [0xFF, 0xD0] + frame + scan),
            ("a reserved marker", Fixture.segment(0xF0, [0]) + frame + scan),
            ("a scan header of the wrong length", frame + Fixture.segment(0xDA, [1, 1, 0, 0, 63]) + Fixture.scanData),
            ("an empty scan header", frame + Fixture.segment(0xDA, []) + Fixture.scanData),
            ("a stuffed zero after a fill byte", frame + scan + [0xFF, 0xFF, 0x00]),
            ("a restart interval of 3 bytes", Fixture.segment(0xDD, [0, 8, 0]) + frame + scan),
            ("no width", Fixture.frame(0, 8) + scan),
            ("no height", Fixture.frame(8, 0) + scan),
            ("a frame header of the wrong length", Fixture.segment(0xC0, [8, 0, 8, 0, 8, 3, 1, 0x11, 0]) + scan),
        ]
        #expect(Self.error(Self.withTables(frame + scan)) == nil)
        for (name, body) in files {
            #expect(Self.error(Self.withTables(body)) == .malformedJPEG, "\(name)")
        }
    }

    /// A file of `body` after the tables a scan needs.
    static func withTables(_ body: [UInt8]) -> Data {
        Data([0xFF, 0xD8] + Fixture.quantization + Fixture.huffman + body + [0xFF, 0xD9])
    }

    @Test func aFrameHasThreeDifferentComponents() {
        let cases: [(String, [UInt8], EmbeddedImageError?)] = [
            ("the largest values", [1, 0x44, 0, 2, 0x11, 0, 3, 0x41, 0], nil),
            ("any identifiers", [82, 0x11, 0, 71, 0x11, 0, 0, 0x11, 0], nil),
            ("an identifier twice", [1, 0x11, 0, 2, 0x11, 0, 1, 0x11, 0], .malformedJPEG),
            ("no horizontal samples", [1, 0x01, 0, 2, 0x11, 0, 3, 0x11, 0], .malformedJPEG),
            ("no vertical samples", [1, 0x10, 0, 2, 0x11, 0, 3, 0x11, 0], .malformedJPEG),
            ("5 samples", [1, 0x51, 0, 2, 0x11, 0, 3, 0x11, 0], .malformedJPEG),
            ("table 4", [1, 0x11, 4, 2, 0x11, 0, 3, 0x11, 0], .malformedJPEG),
        ]
        for (name, components, error) in cases {
            let ids = stride(from: 0, to: 9, by: 3).map { components[$0] }
            let body = Fixture.segment(0xC0, [8, 0, 8, 0, 8, 3] + components) + Fixture.scanHeader(ids) + Fixture.scanData
            #expect(Self.error(Self.withTables(body)) == error, "\(name)")
        }
    }

    // MARK: Scans

    /// What a decoder draws from the scans is all they hold: each component once.
    @Test func aSequentialFrameSendsEachComponentOnce() {
        func scan(_ components: [UInt8], _ first: UInt8 = 0, _ last: UInt8 = 63, high: UInt8 = 0, low: UInt8 = 0,
                  tables: UInt8 = 0) -> [UInt8] {
            Fixture.scanHeader(components, first, last, high: high, low: low, tables: tables)
        }
        let valid = [[scan([1, 2, 3])], [scan([1]), scan([2]), scan([3])], [scan([3]), scan([1, 2])], [scan([1, 3]), scan([2])]]
        let invalid = [
            [scan([1, 2, 3]), scan([1, 2, 3])], [scan([1, 2, 3]), scan([1])], [scan([1]), scan([2]), scan([3]), scan([2])],
            // A component missing, one the frame doesn't have, one twice, and two in the wrong order.
            [scan([1, 2])], [scan([1, 2, 4])], [scan([1, 2, 3]), scan([4])], [scan([1, 1, 2, 3])], [scan([1, 1]), scan([2, 3])],
            [scan([2, 1]), scan([3])],
            // Part of the coefficients, a bit position, and a table there is none of.
            [scan([1, 2, 3], 0, 62)], [scan([1, 2, 3], 1, 63)], [scan([1, 2, 3], 0, 0)], [scan([1, 2, 3], 0, 64)],
            [scan([1, 2, 3], low: 1)], [scan([1, 2, 3], high: 1)], [scan([1, 2, 3], tables: 0x40)], [scan([1, 2, 3], tables: 0x04)],
        ]
        for marker in [0xC0, 0xC1] as [UInt8] {
            for scans in valid {
                #expect(Self.error(Fixture.jpeg(marker: marker, scans: scans)) == nil, "\(scans)")
            }
            for scans in invalid {
                let file = Fixture.jpeg(marker: marker, scans: scans)
                #expect(Self.error(file) == .malformedJPEG, "\(scans)")
                #expect(throws: EmbeddedImageError.malformedJPEG) { try EmbeddedImage.removingMetadata(fromJPEG: file) }
            }
        }
        #expect(Self.error(Fixture.jpeg(marker: 0xC0, components: 1, scans: [scan([1])])) == nil)
        #expect(Self.error(Fixture.jpeg(marker: 0xC0, components: 1, scans: [scan([1, 2, 3])])) == .malformedJPEG)
    }

    /// The rules of a progressive scan script, on a frame of 3 components. `dc` sends every DC coefficient whole.
    @Test func aProgressiveFrameSendsEachBitOnce() {
        func scan(_ components: [UInt8], _ first: UInt8, _ last: UInt8, _ high: UInt8 = 0, _ low: UInt8 = 0) -> [UInt8] {
            Fixture.scanHeader(components, first, last, high: high, low: low)
        }
        let dc = scan([1, 2, 3], 0, 0)
        let valid = [
            [dc], [scan([1], 0, 0), scan([2], 0, 0), scan([3], 0, 0)],
            // What encoders write by default.
            [scan([1, 2, 3], 0, 0, 0, 1), scan([1], 1, 5, 0, 2), scan([3], 1, 63, 0, 1), scan([2], 1, 63, 0, 1),
             scan([1], 6, 63, 0, 2), scan([1], 1, 63, 2, 1), scan([1, 2, 3], 0, 0, 1, 0), scan([3], 1, 63, 1, 0),
             scan([2], 1, 63, 1, 0), scan([1], 1, 63, 1, 0)],
            [dc, scan([1], 1, 1), scan([1], 63, 63), scan([1], 2, 62)],
            [scan([1, 2, 3], 0, 0, 0, 13), scan([1, 2, 3], 0, 0, 13, 12)],
            // Two ranges sent to the same bit are refined as one.
            [dc, scan([1], 1, 5, 0, 1), scan([1], 6, 63, 0, 1), scan([1], 3, 40, 1, 0)],
        ]
        let invalid = [
            // A first scan again: whole coefficients, after some bits, and an overlap of one coefficient.
            [dc, dc], [dc, scan([2], 0, 0)], [scan([1, 2, 3], 0, 0, 0, 1), dc], [dc, scan([1], 1, 63), scan([1], 1, 63)],
            [dc, scan([1], 1, 5), scan([1], 5, 63)], [dc, scan([1], 1, 63, 0, 1), scan([1], 1, 63)],
            // A refinement of what was not sent, of what is whole, from another bit, of two bits, and again.
            [scan([1, 2, 3], 0, 0, 1, 0)], [dc, scan([1, 2, 3], 0, 0, 1, 0)], [dc, scan([1], 1, 63, 1, 0)],
            [scan([1, 2, 3], 0, 0, 0, 2), scan([1, 2, 3], 0, 0, 1, 0)], [scan([1, 2, 3], 0, 0, 0, 2), scan([1, 2, 3], 0, 0, 2, 0)],
            [scan([1, 2, 3], 0, 0, 0, 1), scan([1, 2, 3], 0, 0, 1, 0), scan([1, 2, 3], 0, 0, 1, 0)],
            [scan([1, 2, 3], 0, 0, 0, 1), scan([1, 2, 3], 0, 0, 1, 1)], [scan([1, 2, 3], 0, 0, 0, 1), scan([1, 2, 3], 0, 0, 1, 2)],
            [dc, scan([1], 1, 5, 0, 1), scan([1], 1, 63, 1, 0)], [dc, scan([1], 1, 5, 0, 1), scan([1], 6, 63, 0, 2), scan([1], 1, 63, 2, 1)],
            // AC before DC, of two components, and with DC; ranges that are none; and a bit past the last.
            [scan([1], 1, 63), dc], [scan([1], 0, 0), scan([2], 1, 63), scan([2, 3], 0, 0)], [dc, scan([1, 2], 1, 63)],
            [scan([1, 2, 3], 0, 63)], [scan([1, 2, 3], 0, 5)], [dc, scan([1], 5, 4)], [dc, scan([1], 1, 64)],
            [dc, scan([1], 255, 255)], [scan([1, 2, 3], 0, 0, 0, 14)], [scan([1, 2, 3], 0, 0, 0, 15), scan([1, 2, 3], 0, 0, 15, 14)],
            // A component without a scan, or one the frame doesn't have.
            [scan([1, 2], 0, 0)], [scan([1, 2, 4], 0, 0)], [dc, scan([4], 1, 63)],
        ]
        for scans in valid {
            #expect(Self.error(Fixture.jpeg(marker: 0xC2, scans: scans)) == nil, "\(scans)")
        }
        for scans in invalid {
            let file = Fixture.jpeg(marker: 0xC2, scans: scans)
            #expect(Self.error(file) == .malformedJPEG, "\(scans)")
            #expect(throws: EmbeddedImageError.malformedJPEG) { try EmbeddedImage.removingMetadata(fromJPEG: file) }
        }
    }

    /// A whole second picture after the first: a decoder shows the first, and anyone can cut out the other. Both are real
    /// pictures, in one file as an encoder's segments lie.
    @Test(arguments: [false, true])
    func aSecondPictureIsRefused(_ progressive: Bool) throws {
        let first = try Self.clean(Self.encoded(in: CGColorSpace.sRGB, progressive: progressive))
        let second = try Self.clean(Self.encoded(in: CGColorSpace.sRGB, progressive: progressive, hue: 0.9))
        #expect(try Self.draw(first).samples != Self.draw(second).samples)
        let scan = try #require(second.range(of: Data([0xFF, 0xDA])))
        let both = first.dropLast(2) + second[scan.lowerBound...]
        #expect(try Self.draw(both).samples != nil)
        #expect(Self.error(both) == .malformedJPEG)
        #expect(throws: EmbeddedImageError.malformedJPEG) { try EmbeddedImage.removingMetadata(fromJPEG: both) }
        // With its own Huffman tables too.
        let tables = try #require(second.range(of: Data([0xFF, 0xC4])))
        let head = second[tables.lowerBound..<tables.lowerBound + 2 + Int(second[tables.upperBound]) << 8 + Int(second[tables.upperBound + 1])]
        #expect(Self.error(first.dropLast(2) + head + second[scan.lowerBound...]) == .malformedJPEG)
    }

    static func clean(_ jpeg: Data) throws -> Data {
        try EmbeddedImage.removingMetadata(fromJPEG: jpeg)
    }

    // MARK: Tables

    @Test func aTableIsExactlyOne() {
        func quantization(_ payload: [UInt8]) -> [UInt8] { Fixture.segment(0xDB, payload) }
        func huffman(_ payload: [UInt8]) -> [UInt8] { Fixture.segment(0xC4, payload) }
        let ones = [UInt8](repeating: 1, count: 64), table = Fixture.huffmanTable(0x10)
        let text = Array("The quick brown fox jumps over the lazy dog".utf8)
        let cases: [(String, [UInt8])] = [
            ("no quantization table", quantization([])), ("63 values", quantization([1] + ones.dropLast())),
            ("65 values", quantization([1] + ones + [1])), ("8-bit values called 16-bit", quantization([0x11] + ones)),
            ("127 bytes of 16-bit values", quantization([0x11] + ones + ones.dropLast())), ("precision 2", quantization([0x21] + ones)),
            ("quantization slot 4", quantization([4] + ones)), ("a zero", quantization([1] + ones.dropLast() + [0])),
            ("a 16-bit zero", quantization([0x11] + ones + ones.dropLast(2) + [0, 0])), ("text for a quantization table", quantization(text)),
            ("no Huffman table", huffman([])), ("counts alone", huffman([0x11] + [UInt8](repeating: 0, count: 16))),
            ("15 counts", huffman(Array(table.prefix(16)))), ("a symbol short", huffman(table.dropLast())),
            ("a symbol more", huffman(table + [1])), ("class 2", huffman([0x20] + table.dropFirst())),
            ("Huffman slot 4", huffman([0x14] + table.dropFirst())), ("text for a Huffman table", huffman(text)),
            ("two codes of 1 bit", huffman(Fixture.huffmanTable(0x11, counts: [2], symbols: [0, 1]))),
            ("4 codes of 2 bits", huffman(Fixture.huffmanTable(0x11, counts: [0, 4], symbols: [0, 1, 2, 3]))),
            ("a symbol twice", huffman(Fixture.huffmanTable(0x11, counts: [1, 1], symbols: [7, 7]))),
            ("a DC symbol of 16 bits", huffman(Fixture.huffmanTable(0x01, symbols: [16]))),
        ]
        for (name, segment) in cases {
            let file = Fixture.jpeg(segments: [Fixture.jfif, segment])
            #expect(Self.error(file) == .malformedJPEG, "\(name)")
            #expect(throws: EmbeddedImageError.malformedJPEG, "\(name)") { try EmbeddedImage.removingMetadata(fromJPEG: file) }
        }
    }

    /// Two 16-bit quantization tables in one segment and four Huffman tables in another, each used.
    @Test func aSegmentMayHoldSeveralTables() {
        // Values of 256, whose second byte is 0.
        let wide = [UInt8]((0..<64).flatMap { _ in [1, 0] })
        let quantization = Fixture.segment(0xDB, [0x13] + wide + [0x11] + wide)
        let huffman = Fixture.segment(0xC4, Fixture.huffmanTable(0x03, counts: [1, 1, 1], symbols: [0, 15, 3])
            + Fixture.huffmanTable(0x13, counts: [0, 3, 1], symbols: [1, 0, 0xF0, 2]) + Fixture.huffmanTable(0x01) + Fixture.huffmanTable(0x11))
        let frame = Fixture.segment(0xC1, [8, 0, 8, 0, 8, 3, 1, 0x22, 3, 2, 0x11, 1, 3, 0x11, 1])
        let scan = Fixture.segment(0xDA, [3, 1, 0x33, 2, 0x11, 3, 0x11, 0, 63, 0]) + Fixture.scanData
        let file = Data([0xFF, 0xD8] + quantization + huffman + frame + scan + [0xFF, 0xD9])
        #expect(Self.error(file) == nil)
        #expect(try! EmbeddedImage.removingMetadata(fromJPEG: file) == file)
    }

    @Test func aScanNeedsItsTables() {
        let frame = Fixture.frame(64, 64), scan = Fixture.scanHeader() + Fixture.scanData
        let quantization = Fixture.quantization
        let dc = Fixture.segment(0xC4, Fixture.huffmanTable(0x00)), ac = Fixture.segment(0xC4, Fixture.huffmanTable(0x10))
        func error(_ body: [UInt8]...) -> EmbeddedImageError? {
            Self.error(Data([0xFF, 0xD8] + body.flatMap(\.self) + [0xFF, 0xD9]))
        }
        #expect(error(quantization, dc, ac, frame, scan) == nil)
        #expect(error(frame, ac, dc, quantization, scan) == nil)
        #expect(error(dc, ac, frame, scan) == .malformedJPEG)
        #expect(error(quantization, ac, frame, scan) == .malformedJPEG)
        #expect(error(quantization, dc, frame, scan) == .malformedJPEG)
        #expect(error(quantization, dc, frame, scan, ac) == .malformedJPEG)
        // Each progressive scan needs the one it uses, and one that refines DC coefficients needs none.
        let progressive = Fixture.frame(64, 64, marker: 0xC2)
        let first = Fixture.scanHeader([1, 2, 3], 0, 0, low: 1), refinement = Fixture.scanHeader([1, 2, 3], 0, 0, high: 1)
        let band = Fixture.scanHeader([1], 1, 63)
        #expect(error(quantization, progressive, dc, first, refinement, ac, band) == nil)
        #expect(error(quantization, progressive, ac, first, band) == .malformedJPEG)
        #expect(error(quantization, progressive, dc, first, band) == .malformedJPEG)
        // A table that comes only for the refinement is not used.
        #expect(error(quantization, progressive, dc, first, dc, refinement) == .metadata)
    }

    /// What may stand in a slot once a scan has used what is there. A quantization table stays: another is refused, and the
    /// same one again goes. A Huffman table is written for each scan, so another and the same one again both stand.
    @Test func aUsedQuantizationTableStays() throws {
        let frame = Fixture.frame(64, 64), scans = ([1, 2, 3] as [UInt8]).map { Fixture.scanHeader([$0]) + Fixture.scanData }
        let table = Fixture.quantization, huffman = Fixture.huffman
        let other = Fixture.segment(0xDB, [0] + [UInt8](repeating: 2, count: 64))
        let wide = Fixture.segment(0xDB, [0x10] + (0..<64).flatMap { _ in [0, 1] as [UInt8] })
        func file(_ second: [UInt8], _ third: [UInt8] = [], last: [UInt8] = []) -> Data {
            Data([0xFF, 0xD8] + table + huffman + frame + scans[0] + second + scans[1] + third + scans[2] + last + [0xFF, 0xD9])
        }
        let clean = file([])
        #expect(Self.error(clean) == nil)
        for repeated in [file(table), file(table, table), file([], table), file(table + table), file([], last: table)] {
            #expect(Self.error(repeated) == .metadata)
            #expect(try Self.clean(repeated) == clean)
        }
        // Next to a table that is used, or is not, in the same segment.
        #expect(try Self.clean(file(Fixture.segment(0xDB, Fixture.quantizationTable() + Fixture.quantizationTable(2)))) == clean)
        // Other bytes, the same values in 16 bits, and other bytes after a repeat.
        for changed in [file(other), file(wide), file([], other), file(table, other), file([], last: other)] {
            #expect(Self.error(changed) == .malformedJPEG)
            #expect(throws: EmbeddedImageError.malformedJPEG) { try Self.clean(changed) }
        }
        let otherHuffman = Fixture.segment(0xC4, Fixture.huffmanTable(0x00, symbols: [1]) + Fixture.huffmanTable(0x10, symbols: [1]))
        for kept in [file(huffman), file(huffman, huffman), file(otherHuffman, huffman)] {
            #expect(Self.error(kept) == nil)
            #expect(try Self.clean(kept) == kept)
        }
        #expect(try Self.clean(file(huffman + huffman)) == file(huffman))
        #expect(try Self.clean(file([], last: huffman)) == clean)
    }

    /// The same on a picture that is drawn: its samples are the same without the repeated tables.
    @Test func removingARepeatedTableKeepsTheSamples() throws {
        let vector = try #require(CatalogVectorTests.vectors.first { $0.name == "profile photo in three scans" })
        let image = try #require(try CreatorCatalog.decode(vector.bytes).profile.value?.photo.image)
        let table = try #require(image.data.range(of: Data([0xFF, 0xDB, 0x00, 0x43, 0x01])))
        let last = try #require(image.data.range(of: Data([0xFF, 0xDA]), options: .backwards))
        var repeated = image.data
        repeated.insert(contentsOf: image.data[table.lowerBound..<table.lowerBound + 69], at: last.lowerBound)
        #expect(Self.error(repeated) == .metadata)
        let clean = try Self.clean(repeated)
        #expect(clean == image.data)
        let samples = try #require(try Self.draw(repeated).samples)
        #expect(try Self.draw(clean).samples == samples)
    }

    /// Tables and restart intervals that no scan uses hold bytes that change nothing, so they go, and nothing else does.
    @Test func definitionsNoScanUsesAreRemoved() throws {
        let clean = Fixture.jpeg()
        let quantization = Fixture.segment(0xDB, Fixture.quantizationTable(1)), interval = Fixture.restartInterval
        let huffman = Fixture.segment(0xC4, Fixture.huffmanTable(0x11, counts: [0, 0, 0, 0, 16], symbols: Array(0x41...0x50)))
        for segment in [quantization, huffman, Fixture.quantization, Fixture.huffman, huffman + huffman] {
            let file = Fixture.jpeg(segments: [Fixture.jfif, segment])
            #expect(Self.error(file) == .metadata)
            #expect(try Self.clean(file) == clean)
        }
        for segment in [quantization, huffman, Fixture.huffman, interval] {
            let file = Fixture.jpeg(afterScan: [segment])
            #expect(Self.error(file) == .metadata)
            #expect(try Self.clean(file) == clean)
        }
        // The last of two restart intervals stands.
        let once = Fixture.jpeg(segments: [Fixture.jfif, interval])
        #expect(Self.error(once) == nil)
        #expect(try Self.clean(Fixture.jpeg(segments: [Fixture.jfif, Fixture.segment(0xDD, [0x41, 0x42]), interval])) == once)
        // A segment keeps the tables that are used.
        let body = Fixture.frame(64, 64) + Fixture.scanHeader() + Fixture.scanData + [0xFF, 0xD9]
        let mixed = Data([0xFF, 0xD8] + Fixture.segment(0xDB, Fixture.quantizationTable(2) + Fixture.quantizationTable())
            + Fixture.segment(0xC4, Fixture.huffmanTable(0x00) + Fixture.huffmanTable(0x13) + Fixture.huffmanTable(0x10)) + body)
        #expect(Self.error(mixed) == .metadata)
        #expect(try Self.clean(mixed) == Data([0xFF, 0xD8] + Fixture.quantization + Fixture.huffman + body))
    }

    @Test func otherFramesAreUnsupported() {
        for marker in [0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF] as [UInt8] {
            #expect(Self.error(Fixture.jpeg(frame: Fixture.frame(8, 8, marker: marker))) == .unsupportedFrame, "\(marker)")
        }
        #expect(Self.error(Fixture.jpeg(frame: Fixture.frame(8, 8, marker: 0xC1, precision: 12))) == .unsupportedFrame)
        for components in [0, 2, 4] as [UInt8] {
            #expect(Self.error(Fixture.jpeg(frame: Fixture.frame(8, 8, components: components))) == .unsupportedFrame)
        }
        // A second frame, arithmetic conditioning, and a DNL that gives another height after the scan.
        #expect(Self.error(Fixture.jpeg(frame: Fixture.frame(8, 8) + Fixture.frame(8, 8))) == .unsupportedFrame)
        #expect(Self.error(Fixture.jpeg(segments: [Fixture.segment(0xCC, [0, 1])])) == .unsupportedFrame)
        #expect(Self.error(Fixture.jpeg(afterScan: [Fixture.segment(0xDC, [0xFF, 0xFF])])) == .unsupportedFrame)
    }

    /// Scans that follow every other rule: all DC coefficients, then single AC coefficients, one bit of one at a time.
    @Test func aFileHasAtMost100Scans() {
        let ac = ([1, 2, 3] as [UInt8]).flatMap { component in
            (1...63 as ClosedRange<UInt8>).flatMap { coefficient in
                [Fixture.scanHeader([component], coefficient, coefficient, low: 1),
                 Fixture.scanHeader([component], coefficient, coefficient, high: 1)]
            }
        }
        let scans = [Fixture.scanHeader([1, 2, 3], 0, 0)] + ac
        #expect(scans.count == 379)
        for count in [1, 10, 100] {
            #expect(Self.error(Fixture.jpeg(marker: 0xC2, scans: Array(scans.prefix(count)))) == nil)
        }
        for count in [101, 379] {
            let file = Fixture.jpeg(marker: 0xC2, scans: Array(scans.prefix(count)))
            #expect(Self.error(file) == .tooManyScans)
            #expect(throws: EmbeddedImageError.tooManyScans) { try EmbeddedImage.removingMetadata(fromJPEG: file) }
        }
    }

    /// Everything off the allow-list, wherever it stands: every APPn number, look-alikes of the allowed ones, a second of
    /// each, thumbnails, color profiles, comments, fill bytes and bytes after EOI.
    static let notAllowed: [(String, Data)] = {
        let other = (0xE0...0xEF as ClosedRange<UInt8>).map { ("APP\($0 - 0xE0)", Fixture.segment($0, Array("Other\0".utf8))) }
        let segments = other + [
            ("Exif", Fixture.exif), ("XMP", Fixture.xmp), ("Photoshop", Fixture.photoshop), ("comment", Fixture.comment),
            ("MPF", Fixture.multiPicture), ("a color profile", Fixture.icc),
            ("a color profile in two chunks", Fixture.icc + Fixture.icc),
            ("JFXX with a JPEG that has Exif", Fixture.jfxxJPEG), ("JFXX with a palette", Fixture.jfxxPalette),
            ("JFXX with RGB", Fixture.jfxxRGB), ("JFIF in APP1", [0xFF, 0xE1] + Fixture.jfif.dropFirst(2)),
            ("JFIF without its zero", Fixture.segment(0xE0, Array("JFIF".utf8))),
            ("JFIF of 13 bytes", Fixture.segment(0xE0, Array(Fixture.jfif[4..<17]))),
            ("Adobe of 11 bytes", Fixture.segment(0xEE, Array(Fixture.adobe[4..<15]))),
            ("a second JFIF", Fixture.jfif), ("a second JFIF, with a thumbnail", Fixture.jfif(1, 1, pixels: [7, 7, 7])),
            ("a second JFIF, with text", Fixture.segment(0xE0, Array("JFIF\0secretX\0\0".utf8))),
        ]
        return segments.map { ($0.0, Fixture.jpeg(segments: [Fixture.jfif, $0.1])) }
            + segments.map { ("\($0.0) after the scan", Fixture.jpeg(afterScan: [$0.1])) }
            + [("a fill byte after the scan", Fixture.jpeg(afterScan: [[0xFF]])),
               ("5,000 fill bytes after the scan", Fixture.jpeg(afterScan: [[UInt8](repeating: 0xFF, count: 5_000)])),
               ("a fill byte", Fixture.jpeg(segments: [Fixture.jfif, [0xFF]])),
               ("fill bytes and a comment", Fixture.jpeg(segments: [Fixture.jfif, [0xFF, 0xFF] + Fixture.comment + [0xFF]])),
               ("trailing bytes", Fixture.jpeg() + Data([0])), ("a second file", Fixture.jpeg() + Fixture.jpeg())]
    }()

    @Test func metadataIsRefusedAndRemoved() throws {
        #expect(Self.notAllowed.count == 72)
        for (name, file) in Self.notAllowed {
            #expect(Self.error(file) == .metadata, "\(name)")
            // What is left is exactly the file without it.
            #expect(try EmbeddedImage.removingMetadata(fromJPEG: file) == Fixture.jpeg(), "\(name)")
        }
        // Fill bytes before a restart marker, inside the compressed data.
        let scan = Fixture.scanHeader() + [0x12]
        #expect(Self.error(Self.withTables(Fixture.frame(8, 8) + scan + [0xFF, 0xFF, 0xFF, 0xD0, 0x34])) == .metadata)
        #expect(try Self.clean(Self.withTables(Fixture.frame(8, 8) + scan + [0xFF, 0xFF, 0xFF, 0xD0, 0x34]))
            == Self.withTables(Fixture.frame(8, 8) + scan + [0xFF, 0xD0, 0x34]))
    }

    /// An Adobe header that holds more than its 12 bytes, as image editors write, keeps those, and with them how the colors
    /// are coded. One that says the opposite of the first is refused: decoders follow the one or the other.
    @Test func anAdobeHeaderKeepsItsColorTransform() throws {
        let rgb = Fixture.segment(0xEE, Array("Adobe".utf8) + [0, 100, 0x40, 0, 0, 0, 0])
        for more in [[0], Array("\u{3}\u{1}more".utf8), Array(Fixture.exif)] as [[UInt8]] {
            let long = Fixture.segment(0xEE, Array(rgb.dropFirst(4)) + more)
            #expect(Self.error(Fixture.jpeg(segments: [long])) == .metadata)
            #expect(try Self.clean(Fixture.jpeg(segments: [long])) == Fixture.jpeg(segments: [rgb]))
            #expect(try Self.clean(Fixture.jpeg(segments: [long, rgb], afterScan: [long])) == Fixture.jpeg(segments: [rgb]))
        }
        #expect(Self.error(Fixture.jpeg(segments: [rgb, rgb])) == .metadata)
        #expect(Self.error(Fixture.jpeg(segments: [rgb, Fixture.adobe])) == .malformedJPEG)
        #expect(throws: EmbeddedImageError.malformedJPEG) { try Self.clean(Fixture.jpeg(segments: [rgb], afterScan: [Fixture.adobe])) }
    }

    /// Samples an Adobe header says are RGB, which without it are read as luma and chroma: the picture is drawn the same
    /// before and after.
    @Test func removingMetadataKeepsTheColorsOfAnRGBFile() throws {
        let clean = try Self.clean(Self.encoded(in: CGColorSpace.sRGB))
        let jfif = 2..<2 + Fixture.jfif.count
        #expect(clean[jfif].dropFirst(4).starts(with: Data("JFIF\0".utf8)))
        let transform = Array("Adobe".utf8) + [0, 100, 0, 0, 0, 0, 0]
        func file(_ header: [UInt8]) -> Data { clean[..<2] + header + clean[jfif.upperBound...] }
        let long = file(Fixture.segment(0xEE, transform + [3, 1, 0, 3, 2, 3, 6, 0]))
        let after = try Self.clean(long)
        #expect(after == file(Fixture.segment(0xEE, transform)))
        #expect(Self.error(after) == nil)
        let samples = try #require(try Self.draw(long).samples)
        #expect(try Self.draw(after).samples == samples)
        #expect(try Self.draw(file([])).samples != samples)
    }

    /// A JFIF header that holds more than it may: a thumbnail, its size without its pixels, or bytes after a 0 by 0 one.
    /// The header stays, with its version, units and densities, and nothing else.
    @Test func aJFIFHeaderLosesItsThumbnail() throws {
        let headers = [
            Fixture.jfif(2, 1, pixels: [9, 9, 9, 8, 8, 8]), Fixture.jfif(1, 0), Fixture.jfif(0, 1),
            Fixture.jfif(pixels: [0]), Fixture.jfif(pixels: Array("Exif\0\0GPSLatitude".utf8)),
            Fixture.jfif(0, 255, pixels: Fixture.exif),
        ]
        for header in headers {
            let file = Fixture.jpeg(segments: [Fixture.adobe, header], afterScan: [header])
            #expect(Self.error(file) == .metadata)
            let clean = try EmbeddedImage.removingMetadata(fromJPEG: file)
            #expect(clean == Fixture.jpeg(segments: [Fixture.adobe, Fixture.jfif]))
            #expect(Self.error(clean) == nil)
            #expect(try Self.clean(Fixture.jpeg(segments: [], afterScan: [header])) == Fixture.jpeg(segments: [], afterScan: [Fixture.jfif]))
        }
        let densities = Array("JFIF\0".utf8) + [1, 2, 1, 1, 44, 0, 96]
        let file = Fixture.jpeg(segments: [Fixture.segment(0xE0, densities + [1, 1, 7, 7, 7])])
        #expect(try EmbeddedImage.removingMetadata(fromJPEG: file)
            == Fixture.jpeg(segments: [Fixture.segment(0xE0, densities + [0, 0])]))
    }

    // MARK: Removing metadata

    @Test func removingMetadataKeepsEverythingElseByteForByte() throws {
        let kept = [Fixture.jfif, Fixture.adobe, Fixture.restartInterval]
        let clean = Fixture.jpeg(200, 100, segments: kept)
        #expect(try EmbeddedImage.removingMetadata(fromJPEG: clean) == clean)
        let dirty = [Fixture.exif, Fixture.jfif(1, 1, pixels: [7, 7, 7]), Fixture.xmp, [0xFF, 0xFF] + Fixture.comment,
                     Fixture.jfxxJPEG, Fixture.icc, Fixture.photoshop, Fixture.icc, Fixture.adobe, Fixture.jfxxRGB,
                     Fixture.multiPicture, Fixture.adobe, Fixture.restartInterval]
        let file = Fixture.jpeg(200, 100, segments: dirty, afterScan: [Fixture.comment, Fixture.huffman, Fixture.exif])
            + Fixture.jpeg()
        #expect(try EmbeddedImage.removingMetadata(fromJPEG: file) == clean)
        // A slice of a larger buffer, whose indices don't start at 0.
        #expect(try EmbeddedImage.removingMetadata(fromJPEG: (Data([1, 2, 3]) + file).dropFirst(3)) == clean)
        let image = try EmbeddedImage(jpeg: (Data([1, 2, 3]) + clean).dropFirst(3))
        #expect(image.width == 200)
        #expect(image.data == clean)
        #expect(image.data.startIndex == 0)
    }

    @Test func removingMetadataRefusesWhatIsNotASupportedJPEG() {
        let cases: [(Data, EmbeddedImageError)] = [
            (Data(), .notJPEG), (Fixture.jpeg(segments: [Fixture.exif]).dropLast(), .malformedJPEG),
            (Fixture.jpeg(frame: Fixture.frame(8, 8, components: 4)), .unsupportedFrame),
        ]
        for (file, error) in cases {
            #expect(throws: error) { try EmbeddedImage.removingMetadata(fromJPEG: file) }
        }
    }

    /// Whatever byte is wrong, a file is either refused the same way by both, or what is left of it passes.
    @Test func whatIsLeftAlwaysPasses() throws {
        let segments = [Fixture.exif, Fixture.jfif(1, 1, pixels: [7, 7, 7]), Fixture.jfxxRGB, Fixture.icc, [0xFF] + Fixture.adobe,
                        Fixture.restartInterval, Fixture.segment(0xC4, Fixture.huffmanTable(0x11) + Fixture.huffmanTable(0x01))]
        let progressive = [Fixture.scanHeader([1, 2, 3], 0, 0, low: 1), Fixture.scanHeader([2], 1, 63), Fixture.scanHeader([1], 1, 5, low: 2),
                           Fixture.scanHeader([1], 1, 5, high: 2, low: 1), Fixture.scanHeader([1, 2, 3], 0, 0, high: 1)]
        let files = [Fixture.jpeg(segments: segments, afterScan: [Fixture.comment]) + Data([1]), Fixture.jpeg(marker: 0xC2, scans: progressive)]
        for file in files {
            #expect(Self.error(try Self.clean(file)) == nil)
            var refused = 0
            for index in file.indices {
                for value in [0x00, 0x01, 0x03, 0x11, 0x7F, 0xC0, 0xC4, 0xD0, 0xD9, 0xDA, 0xE1, 0xFF] as [UInt8] {
                    var changed = file
                    changed[index] = value
                    do throws(EmbeddedImageError) {
                        let clean = try EmbeddedImage.removingMetadata(fromJPEG: changed)
                        #expect(Self.error(clean) == nil, "\(value) at \(index)")
                        #expect(try! EmbeddedImage.removingMetadata(fromJPEG: clean) == clean)
                    } catch {
                        refused += 1
                        #expect(Self.error(changed) == error, "\(value) at \(index)")
                    }
                }
            }
            #expect(refused > 100)
        }
    }

    /// Bars of colors around `hue` drawn in `space` and encoded by ImageIO, with a GPS position.
    static func encoded(in space: CFString, progressive: Bool = false, hue: CGFloat = 0.3) throws -> Data {
        let colorSpace = try #require(CGColorSpace(name: space))
        let context = try #require(CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for step in 0..<64 {
            context.setFillColor(red: CGFloat(step) / 64, green: hue, blue: 1 - CGFloat(step) / 64, alpha: 1)
            context.fill(CGRect(x: step * 8, y: 0, width: 8, height: 512 - step * 4))
        }
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.8,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: progressive],
        ]
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// What ImageIO reads back: the decoded samples, the color space's name and the GPS position.
    static func draw(_ jpeg: Data) throws -> (samples: Data?, space: CFString?, gps: Any?) {
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return (image.dataProvider?.data as Data?, image.colorSpace?.name, properties?[kCGImagePropertyGPSDictionary])
    }

    /// ImageIO writes Exif into every JPEG, so what it encodes is refused as it is. Encoded in sRGB, it passes once its
    /// metadata is removed, and is drawn the same.
    @Test(arguments: [false, true])
    func whatImageIOEncodesInSRGBPassesOnceItsMetadataIsRemoved(_ progressive: Bool) throws {
        let encoded = try Self.encoded(in: CGColorSpace.sRGB, progressive: progressive)
        #expect(Self.error(encoded) == .metadata)
        let clean = try EmbeddedImage.removingMetadata(fromJPEG: encoded)
        #expect(clean.count < encoded.count)
        let image = try EmbeddedImage(jpeg: clean)
        #expect(image.width == 512)
        #expect(image.height == 512)
        #expect(throws: Never.self) { try AccountProfile.photoLimits.check(image) }

        let before = try Self.draw(encoded), after = try Self.draw(clean)
        #expect(before.gps != nil)
        #expect(after.gps == nil)
        #expect(before.samples != nil)
        #expect(before.samples == after.samples)
        #expect(before.space == CGColorSpace.sRGB)
        #expect(after.space == CGColorSpace.sRGB)
    }

    /// Why a writer draws in sRGB: a Display P3 image loses its color profile and keeps its samples, which then stand for
    /// other colors.
    @Test func aDisplayP3ImageIsReadAsSRGBAfterwards() throws {
        let encoded = try Self.encoded(in: CGColorSpace.displayP3)
        #expect(encoded.range(of: Data("ICC_PROFILE\0".utf8)) != nil)
        #expect(Self.error(encoded) == .metadata)
        let clean = try EmbeddedImage.removingMetadata(fromJPEG: encoded)
        #expect(clean.range(of: Data("ICC_PROFILE\0".utf8)) == nil)
        #expect(Self.error(clean) == nil)
        let before = try Self.draw(encoded), after = try Self.draw(clean)
        #expect(before.samples == after.samples)
        #expect(before.space == CGColorSpace.displayP3)
        #expect(after.space == CGColorSpace.sRGB)
    }

    // MARK: Limits

    @Test func limitsAreCheckedInOrder() throws {
        let limits = EmbeddedImage.Limits(maxWidth: 100, maxHeight: 50, maxBytes: 2_000, isSquare: true)
        func error(_ width: Int, _ height: Int, size: Int = 2_000) throws -> EmbeddedImageError? {
            let image = try EmbeddedImage(jpeg: Fixture.jpeg(width, height, size: size))
            do {
                try limits.check(image)
                return nil
            } catch {
                return error
            }
        }
        #expect(try error(50, 50) == nil)
        #expect(try error(101, 200, size: 2_001) == .tooManyBytes)
        #expect(try error(101, 50) == .dimensions)
        #expect(try error(51, 51) == .dimensions)
        #expect(try error(100, 50) == .notSquare)
    }
}

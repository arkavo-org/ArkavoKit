import Foundation

/// The segments of one JPEG file (ITU-T T.81), walked marker by marker from the first byte to the end-of-image marker.
/// Nothing is decoded: the frame's size comes from its header, and entropy-coded data is only searched for the marker
/// that ends it.
///
/// The walk refuses what an `EmbeddedImage` may not be:
/// - `.notJPEG`: the bytes don't start with SOI (`FF D8`).
/// - `.unsupportedFrame`: anything but one 8-bit frame of 1 or 3 components, baseline, extended sequential or
///   progressive with Huffman coding (SOF0, SOF1, SOF2). Arithmetic-coded, lossless and hierarchical frames, a second
///   frame, and a DNL segment, which can change the frame's height, are refused.
/// - `.tooManyScans`: more than `maxScans`. A progressive decoder may go over the whole picture once for each scan, and a
///   scan can take as little as 10 bytes, so the limit on the file's size doesn't bound that work.
/// - `.malformedJPEG`: a segment that runs past the end, a missing frame, scan or EOI, a zero width or height, or a
///   marker that has no place there.
///
/// It lists, without refusing, what may not stay in an embedded image: every APPn segment off the allow-list, every
/// comment, and any bytes after EOI. The allow-list is two segments of a fixed size, which have no room for anything else:
/// - APP0 `JFIF`: a payload of exactly 14 bytes whose thumbnail is 0 by 0. A thumbnail can show the picture before it was
///   cropped, or carry metadata of its own, so `JFXX`, which exists to hold one, is not allowed.
/// - APP14 `Adobe`: a payload of exactly 12 bytes, which says how the components are to be read.
///
/// APP2 color profiles are not allowed: one can name a display, its owner or a date in free text.
///
/// A restart interval (DRI) and restart markers are allowed, and are not checked against each other.
struct JPEGSegments {
    /// About ten times what a progressive encoder usually writes for a color picture.
    static let maxScans = 100

    let width: Int
    let height: Int
    /// The segments off the allow-list, in order.
    private(set) var disallowed: [Disallowed] = []
    /// The offset after EOI.
    let end: Int

    struct Disallowed {
        /// From the segment's first `FF` to its last byte.
        let range: Range<Int>
        /// The segment that may stand in its place: the header of a JFIF segment that holds more, and nothing for any other.
        let replacement: [UInt8]
    }

    init(_ bytes: [UInt8]) throws(EmbeddedImageError) {
        guard bytes.starts(with: [0xFF, 0xD8]) else { throw .notJPEG }
        var frame: Frame?
        var scans = 0
        var index = 2
        while true {
            let start = index
            guard let marker = Self.marker(in: bytes, at: &index) else { throw .malformedJPEG }
            if marker == 0xD9 { break }
            // Every other marker that may stand here starts a segment: two bytes of length, which count themselves.
            guard bytes.count - index >= 2 else { throw .malformedJPEG }
            let length = Int(bytes[index]) << 8 | Int(bytes[index + 1])
            guard length >= 2, bytes.count - index >= length else { throw .malformedJPEG }
            let payload = bytes[index + 2..<index + length]
            index += length
            switch marker {
            case 0xC0, 0xC1, 0xC2:
                guard frame == nil else { throw .unsupportedFrame }
                frame = try Frame(payload)
            // Lossless, hierarchical and arithmetic-coded frames, arithmetic conditioning, DNL, DHP and EXP.
            case 0xC3, 0xC5...0xC7, 0xC9...0xCF, 0xDC, 0xDE, 0xDF: throw .unsupportedFrame
            // Huffman and quantization tables.
            case 0xC4, 0xDB: break
            case 0xDD: guard payload.count == 2 else { throw .malformedJPEG }
            case 0xDA:
                guard let frame, let components = payload.first.map(Int.init), (1...frame.components).contains(components),
                      payload.count == 4 + 2 * components else { throw .malformedJPEG }
                scans += 1
                guard scans <= Self.maxScans else { throw .tooManyScans }
                guard Self.skipScan(in: bytes, from: &index) else { throw .malformedJPEG }
            case 0xE0...0xEF, 0xFE:
                if !Self.isAllowed(marker, payload) {
                    disallowed.append(Disallowed(range: start..<index, replacement: Self.replacement(marker, payload)))
                }
            default: throw .malformedJPEG
            }
        }
        guard let frame, scans > 0 else { throw .malformedJPEG }
        width = frame.width
        height = frame.height
        end = index
    }

    private struct Frame {
        let width: Int
        let height: Int
        let components: Int

        /// Sample precision, height, width, the number of components, then three bytes for each.
        init(_ payload: ArraySlice<UInt8>) throws(EmbeddedImageError) {
            let fields = Array(payload)
            guard fields.count >= 6 else { throw .malformedJPEG }
            components = Int(fields[5])
            guard fields[0] == 8, components == 1 || components == 3 else { throw .unsupportedFrame }
            height = Int(fields[1]) << 8 | Int(fields[2])
            width = Int(fields[3]) << 8 | Int(fields[4])
            guard fields.count == 6 + 3 * components, width > 0, height > 0 else { throw .malformedJPEG }
        }
    }

    /// A JFIF header: the identifier, the version, the units and the two densities, then the thumbnail's width and height,
    /// which its pixels follow.
    private static let jfifSize = 14

    private static func isJFIF(_ payload: ArraySlice<UInt8>) -> Bool {
        payload.starts(with: "JFIF\0".utf8) && payload.count >= jfifSize
    }

    /// The header of a JFIF segment with a 0 by 0 thumbnail and nothing after it.
    private static func replacement(_ marker: UInt8, _ payload: ArraySlice<UInt8>) -> [UInt8] {
        guard marker == 0xE0, isJFIF(payload) else { return [] }
        return [0xFF, 0xE0, 0, UInt8(jfifSize + 2)] + payload.prefix(jfifSize - 2) + [0, 0]
    }

    private static func isAllowed(_ marker: UInt8, _ payload: ArraySlice<UInt8>) -> Bool {
        switch marker {
        case 0xE0: isJFIF(payload) && payload.count == jfifSize && payload.suffix(2).elementsEqual([0, 0])
        case 0xEE: payload.starts(with: "Adobe".utf8) && payload.count == 12
        default: false
        }
    }

    /// The marker at `index`, which moves past it: `FF`, any number of `FF` fill bytes, then the marker's code.
    private static func marker(in bytes: [UInt8], at index: inout Int) -> UInt8? {
        guard index < bytes.count, bytes[index] == 0xFF else { return nil }
        while index < bytes.count, bytes[index] == 0xFF { index += 1 }
        guard index < bytes.count else { return nil }
        defer { index += 1 }
        return bytes[index]
    }

    /// Moves `index` over entropy-coded data to the marker that ends it. A stuffed `FF 00` and the restart markers are
    /// part of the data. False when the data has no end.
    private static func skipScan(in bytes: [UInt8], from index: inout Int) -> Bool {
        while let start = bytes[index...].firstIndex(of: 0xFF) {
            index = start
            guard let marker = marker(in: bytes, at: &index) else { return false }
            let isStuffing = marker == 0x00 && index == start + 2
            guard isStuffing || (0xD0...0xD7).contains(marker) else {
                index = start
                return true
            }
        }
        return false
    }
}

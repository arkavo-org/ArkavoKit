import Foundation

/// JPEG files built segment by segment. They are well formed to the marker walk; no decoder is asked to draw them.
enum JPEGFixture {
    static func segment(_ marker: UInt8, _ payload: [UInt8]) -> [UInt8] {
        let length = payload.count + 2
        return [0xFF, marker, UInt8(length >> 8), UInt8(length & 0xFF)] + payload
    }

    /// The identifier, version 1.1, no units, two densities, then the thumbnail: its size and `pixels`.
    static func jfif(_ width: UInt8 = 0, _ height: UInt8 = 0, pixels: [UInt8] = []) -> [UInt8] {
        segment(0xE0, Array("JFIF\0".utf8) + [1, 1, 0, 0, 72, 0, 72, width, height] + pixels)
    }

    static let jfif = jfif()
    /// The three forms of a JFXX thumbnail: a JPEG, which here has Exif of its own, one byte a pixel with a palette, and
    /// three bytes a pixel.
    static let jfxxJPEG = segment(0xE0, Array("JFXX\0".utf8) + [0x10] + [UInt8](jpeg(8, 8, segments: [exif])))
    static let jfxxPalette = segment(0xE0, Array("JFXX\0".utf8) + [0x11, 1, 1] + [UInt8](repeating: 0, count: 768) + [0])
    static let jfxxRGB = segment(0xE0, Array("JFXX\0".utf8) + [0x13, 1, 1, 9, 9, 9])
    static let icc = segment(0xE2, Array("ICC_PROFILE\0".utf8) + [1, 1] + Array("Someone's display".utf8))
    static let adobe = segment(0xEE, Array("Adobe".utf8) + [0, 100, 0, 0, 0, 0, 1])
    static let exif = segment(0xE1, Array("Exif\0\0MM\0*GPSLatitude".utf8))
    static let xmp = segment(0xE1, Array("http://ns.adobe.com/xap/1.0/\0<x/>".utf8))
    static let photoshop = segment(0xED, Array("Photoshop 3.0\0008BIM".utf8))
    static let multiPicture = segment(0xE2, Array("MPF\0MM\0*".utf8))
    static let comment = segment(0xFE, Array("by someone".utf8))
    static let quantization = segment(0xDB, [0] + [UInt8](repeating: 1, count: 64))
    static let huffman = segment(0xC4, [0] + [UInt8](repeating: 0, count: 16))
    static let restartInterval = segment(0xDD, [0, 8])

    static func frame(_ width: Int, _ height: Int, marker: UInt8 = 0xC0, precision: UInt8 = 8,
                      components: UInt8 = 3) -> [UInt8] {
        segment(marker, [precision, UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8), UInt8(width & 0xFF), components]
            + (0..<components).flatMap { [$0 + 1, 0x11, 0] })
    }

    static func scanHeader(components: UInt8 = 3) -> [UInt8] {
        segment(0xDA, [components] + (0..<components).flatMap { [$0 + 1, 0] } + [0, 63, 0])
    }

    /// Entropy-coded data with a stuffed `FF 00` and a restart marker in it.
    static let scanData: [UInt8] = [0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56]

    /// A JPEG of `width` by `height` pixels: `segments` right after SOI, then the tables, the frame, one scan holding
    /// `scanData`, and EOI. `size` pads the scan so the whole file has that many bytes.
    static func jpeg(_ width: Int = 64, _ height: Int = 64, segments: [[UInt8]] = [jfif], frame: [UInt8]? = nil,
                     afterScan: [[UInt8]] = [], size: Int? = nil) -> Data {
        let head = [0xFF, 0xD8] + segments.flatMap(\.self) + quantization + (frame ?? Self.frame(width, height)) + huffman
            + scanHeader() + scanData
        let tail = afterScan.flatMap(\.self) + [0xFF, 0xD9]
        let padding = size.map { [UInt8](repeating: 0x11, count: $0 - head.count - tail.count) } ?? []
        return Data(head + padding + tail)
    }
}

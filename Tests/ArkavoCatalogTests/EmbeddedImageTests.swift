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
        let frame = Fixture.frame(8, 8, marker: marker, components: components)
        let file = [0xFF, 0xD8] + frame + Fixture.scanHeader(components: components) + Fixture.scanData + [0xFF, 0xD9]
        #expect(Self.error(Data(file)) == nil)
    }

    /// JFIF, Adobe, a restart interval, fill bytes and a second scan.
    @Test func theAllowedSegmentsPass() {
        let segments = [Fixture.jfif, Fixture.adobe, Fixture.restartInterval, [0xFF, 0xFF] + Fixture.adobe]
        let secondScan = Fixture.huffman + Fixture.scanHeader(components: 1) + Fixture.scanData + [0xFF, 0xFF, 0xD1, 0x22]
        #expect(Self.error(Fixture.jpeg(segments: segments, afterScan: [secondScan])) == nil)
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
            ("a scan of more components than the frame", Fixture.frame(8, 8, components: 1) + scan),
            ("a scan header of the wrong length", frame + Fixture.segment(0xDA, [1, 1, 0, 0, 63]) + Fixture.scanData),
            ("a stuffed zero after a fill byte", frame + scan + [0xFF, 0xFF, 0x00]),
            ("a restart interval of 3 bytes", Fixture.segment(0xDD, [0, 8, 0]) + frame + scan),
            ("no width", Fixture.frame(0, 8) + scan),
            ("no height", Fixture.frame(8, 0) + scan),
            ("a frame header of the wrong length", Fixture.segment(0xC0, [8, 0, 8, 0, 8, 3, 1, 0x11, 0]) + scan),
        ]
        for (name, body) in files {
            #expect(Self.error(Data([0xFF, 0xD8] + body + [0xFF, 0xD9])) == .malformedJPEG, "\(name)")
        }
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

    /// The first scan is the fixture's own.
    @Test(arguments: [0xC0, 0xC2] as [UInt8])
    func aFileHasAtMost100Scans(_ marker: UInt8) {
        let scan = Fixture.scanHeader(components: 1) + [0x55]
        func file(_ scans: Int) -> Data {
            Fixture.jpeg(512, 512, frame: Fixture.frame(512, 512, marker: marker), afterScan: Array(repeating: scan, count: scans - 1))
        }
        for scans in [1, 10, 100] {
            #expect(Self.error(file(scans)) == nil)
        }
        // The larger file is within every other limit of a photo.
        #expect(file(10_869).count <= AccountProfile.photoLimits.maxBytes)
        for scans in [101, 10_869] {
            #expect(Self.error(file(scans)) == .tooManyScans)
            #expect(throws: EmbeddedImageError.tooManyScans) { try EmbeddedImage.removingMetadata(fromJPEG: file(scans)) }
        }
    }

    /// Everything off the allow-list, wherever it stands: every APPn number, look-alikes of the allowed ones, thumbnails,
    /// color profiles, comments and bytes after EOI.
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
            ("Adobe with more after it", Fixture.segment(0xEE, Array("Adobe".utf8) + [UInt8](repeating: 0, count: 8))),
        ]
        return segments.map { ($0.0, Fixture.jpeg(segments: [Fixture.jfif, $0.1])) }
            + segments.map { ("\($0.0) after the scan", Fixture.jpeg(afterScan: [$0.1])) }
            + [("trailing bytes", Fixture.jpeg() + Data([0])), ("a second file", Fixture.jpeg() + Fixture.jpeg())]
    }()

    @Test func metadataIsRefusedAndRemoved() throws {
        #expect(Self.notAllowed.count == 62)
        for (name, file) in Self.notAllowed {
            #expect(Self.error(file) == .metadata, "\(name)")
            // What is left is exactly the file without it.
            let expected = name.contains("after the scan") || name == "trailing bytes" || name == "a second file"
                ? Fixture.jpeg() : Fixture.jpeg(segments: [Fixture.jfif])
            #expect(try EmbeddedImage.removingMetadata(fromJPEG: file) == expected, "\(name)")
        }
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
            #expect(clean == Fixture.jpeg(segments: [Fixture.adobe, Fixture.jfif], afterScan: [Fixture.jfif]))
            #expect(Self.error(clean) == nil)
        }
        let densities = Array("JFIF\0".utf8) + [1, 2, 1, 1, 44, 0, 96]
        let file = Fixture.jpeg(segments: [Fixture.segment(0xE0, densities + [1, 1, 7, 7, 7])])
        #expect(try EmbeddedImage.removingMetadata(fromJPEG: file)
            == Fixture.jpeg(segments: [Fixture.segment(0xE0, densities + [0, 0])]))
    }

    // MARK: Removing metadata

    @Test func removingMetadataKeepsEverythingElseByteForByte() throws {
        let kept = [Fixture.jfif, Fixture.adobe, Fixture.restartInterval]
        let clean = Fixture.jpeg(200, 100, segments: kept, afterScan: [Fixture.huffman])
        #expect(try EmbeddedImage.removingMetadata(fromJPEG: clean) == clean)
        let dirty = [Fixture.exif, Fixture.jfif(1, 1, pixels: [7, 7, 7]), Fixture.xmp, [0xFF, 0xFF] + Fixture.comment,
                     Fixture.jfxxJPEG, Fixture.icc, Fixture.photoshop, Fixture.icc, Fixture.adobe, Fixture.jfxxRGB,
                     Fixture.multiPicture, Fixture.restartInterval]
        let file = Fixture.jpeg(200, 100, segments: dirty, afterScan: [Fixture.comment, Fixture.huffman, Fixture.exif])
            + Fixture.jpeg()
        #expect(try EmbeddedImage.removingMetadata(fromJPEG: file) == clean)
        // A slice of a larger buffer, whose indices don't start at 0.
        #expect(try EmbeddedImage.removingMetadata(fromJPEG: (Data([1, 2, 3]) + file).dropFirst(3)) == clean)
        #expect(try EmbeddedImage(jpeg: (Data([1, 2, 3]) + clean).dropFirst(3)).width == 200)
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
        let file = Fixture.jpeg(segments: [Fixture.exif, Fixture.jfif(1, 1, pixels: [7, 7, 7]), Fixture.jfxxRGB, Fixture.icc],
                                afterScan: [Fixture.comment]) + Data([1])
        var refused = 0
        for index in file.indices {
            for value in [0x00, 0x01, 0x7F, 0xC0, 0xC4, 0xD0, 0xD9, 0xDA, 0xE1, 0xFF] as [UInt8] {
                var changed = file
                changed[index] = value
                do throws(EmbeddedImageError) {
                    let clean = try EmbeddedImage.removingMetadata(fromJPEG: changed)
                    #expect(Self.error(clean) == nil, "\(value) at \(index)")
                } catch {
                    refused += 1
                    #expect(Self.error(changed) == error, "\(value) at \(index)")
                }
            }
        }
        #expect(refused > 100)
    }

    /// Colored bars drawn in `space` and encoded by ImageIO, with a GPS position.
    static func encoded(in space: CFString, progressive: Bool = false) throws -> Data {
        let colorSpace = try #require(CGColorSpace(name: space))
        let context = try #require(CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for step in 0..<64 {
            context.setFillColor(red: CGFloat(step) / 64, green: 0.3, blue: 1 - CGFloat(step) / 64, alpha: 1)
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

import Foundation

/// Why a value is not an image a document may carry.
public enum EmbeddedImageError: Error, Sendable, Equatable {
    /// Not an object with a text `type`, or an `image/jpeg` without a text `data`.
    case shape
    /// `type` names a format this version doesn't know. The value is kept as it is, not shown
    /// (`EmbeddedImageField.unsupported`).
    case unsupportedType
    /// `data` is not canonical unpadded base64url.
    case encoding
    case tooManyBytes
    /// The bytes don't start as a JPEG.
    case notJPEG
    /// The JPEG's segments don't lead from its start to its end, a table is not exactly one or is missing, or its scans
    /// don't make up one picture: a second one could be hidden behind the first.
    case malformedJPEG
    /// Not one 8-bit baseline, extended sequential or progressive Huffman frame of 1 or 3 components.
    case unsupportedFrame
    /// More than 100 scans, each of which can cost a decoder a pass over the whole picture.
    case tooManyScans
    /// It carries more than the picture: a segment off the allow-list (Exif, XMP, IPTC, a color profile, a thumbnail, a
    /// comment, …), a table no scan uses, a quantization table repeated after one used it, fill bytes between its segments,
    /// or bytes after its end. `EmbeddedImage.removingMetadata(fromJPEG:)` removes them.
    case metadata
    case dimensions
    case notSquare
}

/// An image carried inside a JSON document as `{"type":"image/jpeg","data":"<canonical unpadded base64url>"}`. It
/// belongs to no one document: `AccountProfile` uses it, and any other format may.
///
/// An `EmbeddedImage` is always a JPEG that passed these checks:
/// - One 8-bit frame of 1 or 3 components: baseline, extended sequential or progressive, Huffman-coded, in at most 100
///   scans.
/// - One picture. The scans send every component, and no part of a coefficient twice: each component is in exactly one scan
///   of a sequential frame, and the scans of a progressive one follow the rules of successive approximation.
/// - No segment for anything but the picture. Application segments are allowed by list: one APP0 `JFIF` of exactly 14 bytes
///   with a 0 by 0 thumbnail, and one APP14 `Adobe` of exactly 12. Every other one, `JFXX` and APP2 color profiles included,
///   and every comment is refused wherever it stands. The quantization and Huffman tables are well formed and all used, and
///   no byte stands between segments, before a marker or after the end of the image.
///
/// So the size is what the file declares, and no Exif, XMP, IPTC, color profile, comment, thumbnail or second picture is
/// there for software to find. The checks read segments and never decode a pixel, which leaves two things they don't show:
/// - **That the image decodes.** A file whose compressed data is damaged passes too. Whoever shows one must be ready for a
///   decoder that refuses it.
/// - **That nothing is hidden on purpose.** Bytes inside the compressed data, such as ones after its last block, are not
///   looked at, and the values of a table or a header, such as the densities of `JFIF`, can be chosen to mean something, as
///   can the pixels.
///
/// **The picture is sRGB and upright**, since nothing in the file can say otherwise. A writer draws it upright and in sRGB,
/// encodes that, and then calls `removingMetadata(fromJPEG:)`. A reader takes the colors as sRGB.
///
/// Other keys of the object are ignored and kept, so a later version can add one, such as a text alternative.
public struct EmbeddedImage: Sendable, Equatable {
    /// The one `type` this version knows.
    public static let jpegType = "image/jpeg"
    private static let keys: Set<StrictJSON.Key> = ["type", "data"]

    public var type: String { Self.jpegType }
    /// The JPEG file.
    public let data: Data
    /// Pixels, from the frame header.
    public let width: Int
    public let height: Int
    private let unknown: UnknownMembers

    /// The image object's other keys, kept when it is written.
    public var unknownKeys: [String] { unknown.names }

    /// Checks a JPEG file. What encoders write usually needs `removingMetadata(fromJPEG:)` first. A document's limits on
    /// the size are apart: `Limits.check(_:)`.
    public init(jpeg: Data) throws(EmbeddedImageError) {
        try self.init(jpeg: jpeg, unknown: [:])
    }

    private init(jpeg: Data, unknown: UnknownMembers) throws(EmbeddedImageError) {
        let bytes = [UInt8](jpeg)
        let segments = try JPEGSegments(bytes)
        guard segments.disallowed.isEmpty, segments.end == bytes.count else { throw .metadata }
        // A copy: `jpeg` may be a slice, whose indices don't start at 0 and which keeps the whole buffer.
        data = Data(bytes)
        width = segments.width
        height = segments.height
        self.unknown = unknown
    }

    /// `jpeg` without what `init(jpeg:)` refuses as `.metadata`, and otherwise byte for byte, the compressed picture
    /// included: nothing is encoded again. The first `JFIF` and the first `Adobe` segment stay, without what they hold beyond
    /// their header, since the second says how the colors are coded. The result always passes `init(jpeg:)`. A file that is
    /// not a well-formed JPEG of one picture in a supported frame throws the error `init(jpeg:)` would.
    ///
    /// **Draw the picture upright and in sRGB before encoding it.** The Exif orientation and the color profile are removed
    /// with the rest, and no pixel is turned or converted to make up for them: a picture that needs its orientation is then
    /// shown on its side, and one encoded in another color space, such as Display P3, with the wrong colors.
    public static func removingMetadata(fromJPEG jpeg: Data) throws(EmbeddedImageError) -> Data {
        let bytes = [UInt8](jpeg)
        let segments = try JPEGSegments(bytes)
        var output = Data(capacity: segments.end)
        var index = 0
        for segment in segments.disallowed {
            output.append(contentsOf: bytes[index..<segment.range.lowerBound])
            output.append(contentsOf: segment.replacement)
            index = segment.range.upperBound
        }
        output.append(contentsOf: bytes[index..<segments.end])
        return output
    }

    /// The largest image one field of a document takes.
    public struct Limits: Sendable, Equatable {
        /// Pixels.
        public let maxWidth: Int
        public let maxHeight: Int
        /// The JPEG file's bytes, before base64url.
        public let maxBytes: Int
        public let isSquare: Bool

        public init(maxWidth: Int, maxHeight: Int, maxBytes: Int, isSquare: Bool = false) {
            self.maxWidth = maxWidth
            self.maxHeight = maxHeight
            self.maxBytes = maxBytes
            self.isSquare = isSquare
        }

        /// Throws `.tooManyBytes`, `.dimensions` or `.notSquare`, in that order.
        public func check(_ image: EmbeddedImage) throws(EmbeddedImageError) {
            guard image.data.count <= maxBytes else { throw .tooManyBytes }
            guard image.width <= maxWidth, image.height <= maxHeight else { throw .dimensions }
            guard !isSquare || image.width == image.height else { throw .notSquare }
        }
    }

    // MARK: - JSON

    /// Reads an `image/jpeg` object. `EmbeddedImageField` has already looked at `type`.
    init(_ object: [StrictJSON.Key: StrictJSON], limits: Limits) throws(EmbeddedImageError) {
        guard let text = object["data"]?.string else { throw .shape }
        guard let jpeg = Base64URL.decode(text) else { throw .encoding }
        guard jpeg.count <= limits.maxBytes else { throw .tooManyBytes }
        try self.init(jpeg: jpeg, unknown: UnknownMembers(object, except: Self.keys))
        try limits.check(self)
    }

    var json: CanonicalJSON {
        var members = unknown
        members["type"] = CanonicalJSON(.string(type))
        members["data"] = CanonicalJSON(.string(Base64URL.encode(data)))
        return CanonicalJSON(object: members)
    }
}

/// An image field of a document, in one of three states.
public enum EmbeddedImageField: Sendable, Equatable {
    /// No image: the document has none, or had one that broke the rules, which its issues say.
    case absent
    case image(EmbeddedImage)
    /// An image in a format this version doesn't know. There is nothing to show, but writing the document again keeps it.
    case unsupported(UnsupportedImage)

    /// The image to show, if there is one.
    public var image: EmbeddedImage? {
        if case .image(let image) = self { image } else { nil }
    }

    /// Reads a field. An unknown `type` is kept whatever else the object holds, and is also an issue; anything else that
    /// breaks a rule is an issue and leaves the field absent.
    static func decode(_ value: StrictJSON?,
                       limits: EmbeddedImage.Limits) -> (field: EmbeddedImageField, issue: EmbeddedImageError?) {
        guard let value else { return (.absent, nil) }
        guard let object = value.object, let type = object["type"]?.string else { return (.absent, .shape) }
        guard type.utf8.elementsEqual(EmbeddedImage.jpegType.utf8) else {
            return (.unsupported(UnsupportedImage(type: type, json: CanonicalJSON(value))), .unsupportedType)
        }
        do {
            return (.image(try EmbeddedImage(object, limits: limits)), nil)
        } catch {
            return (.absent, error)
        }
    }

    var json: CanonicalJSON? {
        switch self {
        case .absent: nil
        case .image(let image): image.json
        case .unsupported(let image): image.json
        }
    }
}

/// An image object of a format this version doesn't know, kept as it was read.
public struct UnsupportedImage: Sendable, Equatable {
    public let type: String
    let json: CanonicalJSON
}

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
    /// The JPEG's segments don't lead from its start to its end.
    case malformedJPEG
    /// Not one 8-bit baseline, extended sequential or progressive Huffman frame of 1 or 3 components.
    case unsupportedFrame
    /// It carries more than the picture and how to show it: a segment off the allow-list (Exif, XMP, IPTC, a comment,
    /// …) or bytes after its end. `EmbeddedImage.removingMetadata(fromJPEG:)` removes both.
    case metadata
    case dimensions
    case notSquare
}

/// An image carried inside a JSON document as `{"type":"image/jpeg","data":"<canonical unpadded base64url>"}`. It
/// belongs to no one document: `AccountProfile` uses it, and any other format may.
///
/// An `EmbeddedImage` is always a JPEG that passed these checks, so its size and its freedom from metadata can be relied
/// on. They read the file's segments and never decode a pixel, so they don't promise that a decoder can draw it.
/// - One 8-bit frame of 1 or 3 components: baseline, extended sequential or progressive, Huffman-coded.
/// - No segment that can say where, when or by whom a picture was taken. Application segments are allowed by list: APP0
///   `JFIF` and `JFXX`, APP2 ICC profiles in any number of chunks, and APP14 `Adobe`. Every other one, and every comment,
///   is refused wherever it stands, as are bytes after the end of the image.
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
        let segments = try JPEGSegments([UInt8](jpeg))
        guard segments.disallowed.isEmpty, segments.end == jpeg.count else { throw .metadata }
        data = jpeg
        width = segments.width
        height = segments.height
        self.unknown = unknown
    }

    /// `jpeg` without the segments and trailing bytes `init(jpeg:)` refuses as `.metadata`, and otherwise byte for byte,
    /// the compressed picture included: nothing is encoded again. The result always passes `init(jpeg:)`. A file that is
    /// not a well-formed JPEG of a supported frame throws the error `init(jpeg:)` would.
    ///
    /// An Exif orientation goes with the rest, so draw a rotated picture upright before encoding it.
    public static func removingMetadata(fromJPEG jpeg: Data) throws(EmbeddedImageError) -> Data {
        let bytes = [UInt8](jpeg)
        let segments = try JPEGSegments(bytes)
        var output = Data(capacity: segments.end)
        var index = 0
        for range in segments.disallowed {
            output.append(contentsOf: bytes[index..<range.lowerBound])
            index = range.upperBound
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

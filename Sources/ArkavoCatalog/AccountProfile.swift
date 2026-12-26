import Foundation

/// Why a profile's description is not one.
public enum ProfileDescriptionError: Error, Sendable, Equatable {
    case notText
    /// More than `AccountProfile.maxDescriptionBytes`.
    case tooLong
    /// A control character other than a line feed.
    case controlCharacter
    /// Nothing but white space.
    case blank
}

/// What a reader found wrong with one field of a profile. It never costs the profile's other fields, or the document that
/// carries the profile.
public enum AccountProfileIssue: Sendable, Equatable {
    case description(ProfileDescriptionError)
    case photo(EmbeddedImageError)
    case banner(EmbeddedImageError)

    /// Whether the field is kept and written again although it can't be shown, because its format is unknown. A field
    /// with any other issue is dropped.
    public var isKept: Bool {
        switch self {
        case .description: false
        case .photo(let error), .banner(let error): error == .unsupportedType
        }
    }
}

/// Why bytes are not a profile, or a profile can't be written.
public enum AccountProfileError: Error, Sendable, Equatable {
    /// More bytes than the caller allows.
    case tooLarge
    /// Not one strict JSON object.
    case malformed
    /// A field that breaks its rules, which a reader would drop. Only writing throws it.
    case field(AccountProfileIssue)
}

/// What an account says about itself: a JSON object of `description`, `photo` and `banner`, each optional.
///
/// The object stands on its own. It names no account and no format version, so whatever carries it says whose it is and
/// protects it: `CreatorCatalog` embeds it under `profile`, and `decode(_:maxBytes:)` and `encoded()` read and write it
/// alone.
///
/// - `description`: 1–1,000 UTF-8 bytes that are not all white space, with no control character (general category Cc:
///   C0, DEL and C1) except line feed. It is kept as written, not trimmed.
/// - `photo`: an `EmbeddedImage`, square, at most 512 by 512 pixels and 131,072 bytes.
/// - `banner`: an `EmbeddedImage` of at most 1,500 by 500 pixels and 262,144 bytes.
///
/// A reader never refuses a profile for its content. A field that breaks its rules is left out and becomes an issue; an
/// image whose `type` is unknown is kept but not shown (`EmbeddedImageField.unsupported`); any other key is ignored and
/// kept, at any depth. Writing is strict: a field a reader would drop is an error.
///
/// Change the fields of the profile that was read, rather than writing a new one, to keep what this version doesn't know.
public struct AccountProfile: Sendable, Equatable {
    public static let maxDescriptionBytes = 1_000
    public static let photoLimits = EmbeddedImage.Limits(maxWidth: 512, maxHeight: 512, maxBytes: 131_072, isSquare: true)
    public static let bannerLimits = EmbeddedImage.Limits(maxWidth: 1_500, maxHeight: 500, maxBytes: 262_144)

    private static let keys: Set<StrictJSON.Key> = ["description", "photo", "banner"]

    public var description: String?
    public var photo: EmbeddedImageField
    public var banner: EmbeddedImageField
    private var unknown: UnknownMembers = [:]

    /// The profile's keys this version doesn't know, kept when it is written. An image's own are
    /// `EmbeddedImage.unknownKeys`.
    public var unknownKeys: [String] { unknown.names }

    /// Nothing is checked until the profile is written.
    public init(description: String? = nil, photo: EmbeddedImage? = nil, banner: EmbeddedImage? = nil) {
        self.description = description
        self.photo = photo.map(EmbeddedImageField.image) ?? .absent
        self.banner = banner.map(EmbeddedImageField.image) ?? .absent
    }

    /// Checks a description before it is set, by the rules above.
    public static func check(description: String) throws(ProfileDescriptionError) {
        guard description.utf8.count <= maxDescriptionBytes else { throw .tooLong }
        guard description.unicodeScalars.allSatisfy({ $0 == "\n" || $0.properties.generalCategory != .control }) else {
            throw .controlCharacter
        }
        guard description.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) else { throw .blank }
    }

    // MARK: - Encoding

    /// The profile's JSON object: sorted keys and unescaped slashes. It throws `.field` for the first field a reader would
    /// drop.
    public func encoded() throws(AccountProfileError) -> Data {
        let json = json
        guard let object = StrictJSON.parse(Data(json.bytes))?.object else { throw .malformed }
        if let dropped = Self.decode(object).issues.first(where: { !$0.isKept }) { throw .field(dropped) }
        return Data(json.bytes)
    }

    /// The bytes of the profile's JSON object as `encoded()` writes it, valid or not.
    public var encodedSize: Int { json.bytes.count }

    var json: CanonicalJSON {
        var members = unknown
        members["description"] = description.map { CanonicalJSON(.string($0)) }
        members["photo"] = photo.json
        members["banner"] = banner.json
        return CanonicalJSON(object: members)
    }

    // MARK: - Decoding

    /// Reads a profile object on its own: one strict JSON object (`StrictJSON`: UTF-8, no byte-order mark, nothing after
    /// it, no repeated key at any depth, at most 32 levels) of at most `maxBytes`, which is the caller's to set. The
    /// issues are in the order `description`, `photo`, `banner`.
    public static func decode(_ json: Data, maxBytes: Int) throws(AccountProfileError)
        -> (profile: AccountProfile, issues: [AccountProfileIssue]) {
        guard json.count <= maxBytes else { throw .tooLarge }
        guard let object = StrictJSON.parse(json)?.object else { throw .malformed }
        return decode(object)
    }

    static func decode(_ object: [StrictJSON.Key: StrictJSON]) -> (profile: AccountProfile, issues: [AccountProfileIssue]) {
        var profile = AccountProfile()
        var issues: [AccountProfileIssue] = []
        if let value = object["description"] {
            do throws(ProfileDescriptionError) {
                guard let text = value.string else { throw .notText }
                try check(description: text)
                profile.description = text
            } catch {
                issues.append(.description(error))
            }
        }
        let photo = EmbeddedImageField.decode(object["photo"], limits: photoLimits)
        profile.photo = photo.field
        if let error = photo.issue { issues.append(.photo(error)) }
        let banner = EmbeddedImageField.decode(object["banner"], limits: bannerLimits)
        profile.banner = banner.field
        if let error = banner.issue { issues.append(.banner(error)) }
        profile.unknown = UnknownMembers(object, except: keys)
        return (profile, issues)
    }
}

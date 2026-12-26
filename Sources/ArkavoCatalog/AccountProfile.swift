import Foundation

/// Why a profile's description is not one.
public enum ProfileDescriptionError: Error, Sendable, Equatable {
    case notText
    /// More than `AccountProfile.maxDescriptionBytes`.
    case tooLong
    /// A control character other than a line feed, or a bidirectional embedding, override or isolate control, which can
    /// make text read in another order than it is written in.
    case controlCharacter
    /// Nothing that can be seen: only white space, characters that are never drawn, such as a zero-width space, and
    /// private-use ones.
    case blank
}

/// What a reader found wrong with a profile. An issue with one field never costs the others, and none costs the document
/// that carries the profile.
public enum AccountProfileIssue: Sendable, Equatable {
    /// `critical` is not a list of different keys that the profile has, besides `critical`. What the profile needs of a
    /// reader is not known, so the whole profile is unsupported.
    case critical
    /// The profile can't be read without understanding the key at this position in `critical`, which this version doesn't
    /// know, so the whole profile is unsupported.
    case unsupportedCritical(Int)
    case description(ProfileDescriptionError)
    case photo(EmbeddedImageError)
    case banner(EmbeddedImageError)

    /// Whether what the issue is about is kept and written again although it can't be shown: the whole profile, or an image
    /// of an unknown format. A field with any other issue is dropped.
    public var isKept: Bool {
        switch self {
        case .critical, .unsupportedCritical: true
        case .description: false
        case .photo(let error), .banner(let error): error == .unsupportedType
        }
    }
}

/// Why bytes are not a profile, or a profile can't be written.
public enum AccountProfileError: Error, Sendable, Equatable {
    /// More bytes than the caller allows.
    case tooLarge
    /// Not one strict JSON object of at most `AccountProfile.maxDepth` levels.
    case malformed
    /// A field that breaks its rules, which a reader would drop. Only writing throws it.
    case field(AccountProfileIssue)
}

/// The profile a document carries, in one of three states.
public enum AccountProfileField: Sendable, Equatable {
    /// No profile. `AccountProfile.decode(_:maxBytes:)` never gives it.
    case absent
    case profile(AccountProfile)
    /// A profile this version can't read, because of its `critical`. There is nothing to show, but it is kept.
    case unsupported(UnsupportedProfile)

    /// The profile to show or edit, if there is one.
    public var value: AccountProfile? {
        if case .profile(let profile) = self { profile } else { nil }
    }

    var json: CanonicalJSON? {
        switch self {
        case .absent: nil
        case .profile(let profile): profile.json
        case .unsupported(let profile): profile.json
        }
    }
}

/// A profile object this version can't read, kept as it was read.
public struct UnsupportedProfile: Sendable, Equatable {
    let json: CanonicalJSON

    /// The profile's JSON object, every value as it was read.
    public func encoded() -> Data { Data(json.bytes) }
}

/// What an account says about itself: a JSON object of `description`, `photo` and `banner`, each optional.
///
/// The object stands on its own. It names no account and no format version, so whatever carries it says whose it is and
/// protects it: `CreatorCatalog` embeds it under `profile`, and `decode(_:maxBytes:)` and `encoded()` read and write it
/// alone.
///
/// - `description`: at most 1,000 UTF-8 bytes, kept as written, not trimmed.
///   - No control character (general category Cc: C0, DEL and C1) except line feed, and no bidirectional embedding,
///     override or isolate control (U+202A–U+202E, U+2066–U+2069). The marks U+200E, U+200F and U+061C, which open no span
///     and which right-to-left text needs, are allowed.
///   - At least one character that can be seen, which these can't: white space (White_Space), default-ignorable characters
///     (Default_Ignorable_Code_Point: zero-width characters, variation selectors, tags, fillers, …), U+2800, U+FFF9–U+FFFB,
///     U+1D159, private-use characters (general category Co) and noncharacters (U+FDD0–U+FDEF, and the last two code points
///     of each plane). Beside one that can be seen, all are allowed.
///
///     A code point that is not assigned counts as one that can be seen. Which are assigned depends on the Unicode version
///     of the system that asks, so counting them as invisible would drop, on an older system, a description of characters
///     that are new.
/// - `photo`: an `EmbeddedImage`, square, at most 512 by 512 pixels and 131,072 bytes.
/// - `banner`: an `EmbeddedImage` of at most 1,500 by 500 pixels and 262,144 bytes.
/// - `critical`: an array of the profile's other keys that a reader must understand, each named once.
///
/// A reader never refuses a profile for its content. A field that breaks its rules is left out and becomes an issue; an
/// image whose `type` is unknown is kept but not shown (`EmbeddedImageField.unsupported`); any other key is ignored and
/// kept, at any depth. A profile whose `critical` names a key this version doesn't know, or doesn't have the form above, is
/// kept whole and not shown (`AccountProfileField.unsupported`): no part of it is judged, since a later version may have
/// changed what the parts mean. Writing is strict: a field a reader would drop is an error.
///
/// With every field at its limit the object takes 525,388 bytes, and up to 1,000 more when the description needs escapes.
///
/// **Later versions.** A writer drops a known field it finds invalid, for good, and a `profile` that is not an object the
/// same way. So a rule of `description`, `photo` or `banner` can't be relaxed under the same key, for example to allow a
/// larger photo: an older version that writes the profile again would lose it. The new value needs a new key, named in
/// `critical`, which makes an older version keep the whole profile and not edit part of it. An image of a new `type` needs
/// neither, since every version keeps it.
///
/// Change the fields of the profile that was read, rather than writing a new one, to keep what this version doesn't know.
public struct AccountProfile: Sendable, Equatable {
    public static let maxDescriptionBytes = 1_000
    public static let photoLimits = EmbeddedImage.Limits(maxWidth: 512, maxHeight: 512, maxBytes: 131_072, isSquare: true)
    public static let bannerLimits = EmbeddedImage.Limits(maxWidth: 1_500, maxHeight: 500, maxBytes: 262_144)
    /// The most nested arrays and objects a profile has, itself included: one level less than a `/2` catalog document, which
    /// has the profile at its second.
    public static let maxDepth = StrictJSON.maxDepth - 1

    private static let keys: Set<StrictJSON.Key> = ["description", "photo", "banner"]

    public var description: String? {
        didSet { if description == nil { critical.remove("description") } }
    }
    public var photo: EmbeddedImageField {
        didSet { if photo == .absent { critical.remove("photo") } }
    }
    public var banner: EmbeddedImageField {
        didSet { if banner == .absent { critical.remove("banner") } }
    }
    private var unknown: UnknownMembers = [:]
    private var critical = CriticalKeys()

    /// The profile's keys this version doesn't know, kept when it is written. An image's own are
    /// `EmbeddedImage.unknownKeys`.
    public var unknownKeys: [String] { unknown.names }

    /// Nothing is checked until the profile is written.
    public init(description: String? = nil, photo: EmbeddedImage? = nil, banner: EmbeddedImage? = nil) {
        self.description = description
        self.photo = photo.map(EmbeddedImageField.image) ?? .absent
        self.banner = banner.map(EmbeddedImageField.image) ?? .absent
    }

    /// The same profile, byte for byte: two spellings of a description that Unicode holds equivalent, such as `é` as one
    /// character or as two, are different descriptions.
    public static func == (lhs: AccountProfile, rhs: AccountProfile) -> Bool {
        lhs.description.map { Array($0.utf8) } == rhs.description.map { Array($0.utf8) } && lhs.photo == rhs.photo
            && lhs.banner == rhs.banner && lhs.unknown == rhs.unknown && lhs.critical == rhs.critical
    }

    /// Checks a description before it is set, by the rules above.
    public static func check(description: String) throws(ProfileDescriptionError) {
        guard description.utf8.count <= maxDescriptionBytes else { throw .tooLong }
        guard description.unicodeScalars.allSatisfy({ $0 == "\n" || !isControl($0) }) else { throw .controlCharacter }
        guard description.unicodeScalars.contains(where: canBeSeen) else { throw .blank }
    }

    private static func canBeSeen(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        // A braille pattern without dots, the interlinear annotation controls, a notehead that is not drawn.
        case 0x2800, 0xFFF9...0xFFFB, 0x1D159: false
        // Noncharacters.
        case 0xFDD0...0xFDEF: false
        case let value where value & 0xFFFE == 0xFFFE: false
        default:
            !scalar.properties.isWhitespace && !scalar.properties.isDefaultIgnorableCodePoint
                && scalar.properties.generalCategory != .privateUse
        }
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x202A...0x202E, 0x2066...0x2069: true
        default: scalar.properties.generalCategory == .control
        }
    }

    // MARK: - Encoding

    /// The profile's JSON object: sorted keys and unescaped slashes. It throws `.field` for the first field a reader would
    /// drop.
    public func encoded() throws(AccountProfileError) -> Data {
        let json = json
        guard let object = StrictJSON.parse(Data(json.bytes), maxDepth: Self.maxDepth)?.object else { throw .malformed }
        let read = Self.decode(object)
        if let dropped = read.issues.first(where: { !$0.isKept }) { throw .field(dropped) }
        guard read.profile == .profile(self) else { throw .malformed }
        return Data(json.bytes)
    }

    /// The bytes of the profile's JSON object as `encoded()` writes it, valid or not.
    public var encodedSize: Int { json.bytes.count }

    var json: CanonicalJSON {
        var members = unknown
        members["description"] = description.map { CanonicalJSON(.string($0)) }
        members["photo"] = photo.json
        members["banner"] = banner.json
        members[CriticalKeys.key] = critical.json
        return CanonicalJSON(object: members)
    }

    // MARK: - Decoding

    /// Reads a profile object on its own: one strict JSON object (`StrictJSON`: UTF-8, no byte-order mark, nothing after
    /// it, no repeated key at any depth, at most `maxDepth` levels) of at most `maxBytes`, which is the caller's to set. It
    /// is `.profile`, or `.unsupported` with the one issue that says why. The issues of a `.profile` are in the order
    /// `description`, `photo`, `banner`.
    public static func decode(_ json: Data, maxBytes: Int) throws(AccountProfileError)
        -> (profile: AccountProfileField, issues: [AccountProfileIssue]) {
        guard json.count <= maxBytes else { throw .tooLarge }
        guard let object = StrictJSON.parse(json, maxDepth: maxDepth)?.object else { throw .malformed }
        return decode(object)
    }

    static func decode(_ object: [StrictJSON.Key: StrictJSON])
        -> (profile: AccountProfileField, issues: [AccountProfileIssue]) {
        var profile = AccountProfile()
        var issues: [AccountProfileIssue] = []
        do throws(CriticalKeys.Fault) {
            profile.critical = try CriticalKeys(object, understood: keys)
        } catch {
            let issue: AccountProfileIssue = switch error {
            case .malformed: .critical
            case .unknown(let index): .unsupportedCritical(index)
            }
            return (.unsupported(UnsupportedProfile(json: CanonicalJSON(.object(object)))), [issue])
        }
        profile.unknown = UnknownMembers(object, except: keys.union([CriticalKeys.key]))
        // Each field is set even when it is absent, which takes its key out of `critical`.
        var description: String?
        if let value = object["description"] {
            do throws(ProfileDescriptionError) {
                guard let text = value.string else { throw .notText }
                try check(description: text)
                description = text
            } catch {
                issues.append(.description(error))
            }
        }
        profile.description = description
        let photo = EmbeddedImageField.decode(object["photo"], limits: photoLimits)
        profile.photo = photo.field
        if let error = photo.issue { issues.append(.photo(error)) }
        let banner = EmbeddedImageField.decode(object["banner"], limits: bannerLimits)
        profile.banner = banner.field
        if let error = banner.issue { issues.append(.banner(error)) }
        return (.profile(profile), issues)
    }
}

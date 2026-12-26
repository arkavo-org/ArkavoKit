import Foundation
import Testing
@testable import ArkavoCatalog

/// The profile object read and written on its own, without a catalog around it.
struct AccountProfileTests {
    static let maxBytes = 1_048_576
    static let photoFile = JPEGFixture.jpeg(256, 256)
    static let bannerFile = JPEGFixture.jpeg(1_500, 500)

    static func full() throws -> AccountProfile {
        AccountProfile(description: "Line one\nLine \"two\" — 🎥 \\", photo: try EmbeddedImage(jpeg: photoFile),
                       banner: try EmbeddedImage(jpeg: bannerFile))
    }

    static func decode(_ json: String) throws -> (profile: AccountProfile, issues: [AccountProfileIssue]) {
        try AccountProfile.decode(Data(json.utf8), maxBytes: maxBytes)
    }

    static func image(_ file: Data, extra: String = "") -> String {
        #"{"type":"image/jpeg","data":"\#(Base64URL.encode(file))"\#(extra)}"#
    }

    // MARK: Round trips

    @Test func encodesTheFrozenFormat() throws {
        let photo = Base64URL.encode(Self.photoFile), banner = Base64URL.encode(Self.bannerFile)
        #expect(String(decoding: try Self.full().encoded(), as: UTF8.self)
            == #"{"banner":{"data":"\#(banner)","type":"image/jpeg"},"description":"Line one\nLine \"two\" — 🎥 \\","photo":{"data":"\#(photo)","type":"image/jpeg"}}"#)
        #expect(try AccountProfile().encoded() == Data("{}".utf8))
    }

    @Test func aProfileRoundTrips() throws {
        let profile = try Self.full()
        let data = try profile.encoded()
        let read = try AccountProfile.decode(data, maxBytes: data.count)
        #expect(read.profile == profile)
        #expect(read.issues.isEmpty)
        #expect(read.profile.photo.image?.width == 256)
        #expect(read.profile.banner.image?.data == Self.bannerFile)
        #expect(profile.encodedSize == data.count)
        #expect(try Self.decode("{}").profile == AccountProfile())
    }

    /// Every field at its limit takes 525,388 bytes, or 526,388 when every byte of the description needs an escape.
    @Test func everyFieldAtItsLimitIsValid() throws {
        let photo = try EmbeddedImage(jpeg: JPEGFixture.jpeg(512, 512, size: 131_072))
        let banner = try EmbeddedImage(jpeg: JPEGFixture.jpeg(1_500, 500, size: 262_144))
        let plain = AccountProfile(description: String(repeating: "d", count: 1_000), photo: photo, banner: banner)
        #expect(try plain.encoded().count == 525_388)
        let escaped = AccountProfile(description: String(repeating: "\"", count: 1_000), photo: photo, banner: banner)
        #expect(try escaped.encoded().count == 526_388)
        #expect(try AccountProfile.decode(escaped.encoded(), maxBytes: Self.maxBytes).profile == escaped)
    }

    // MARK: Descriptions

    @Test func descriptionsThatAreKept() throws {
        for text in [String(repeating: "a", count: 1_000), String(repeating: "é", count: 500), "  spaced \n", "\n.", "a\u{2028}b"] {
            let read = try AccountProfile.decode(AccountProfile(description: text).encoded(), maxBytes: Self.maxBytes)
            #expect(read.profile.description?.utf8.elementsEqual(text.utf8) == true)
            #expect(read.issues.isEmpty)
        }
    }

    @Test func descriptionsThatAreDropped() throws {
        let cases: [(String, ProfileDescriptionError)] = [
            ("7", .notText), ("null", .notText), (#"["a"]"#, .notText),
            ("\"\(String(repeating: "a", count: 1_001))\"", .tooLong),
            ("\"\(String(repeating: "é", count: 501))\"", .tooLong),
            (#""a\tb""#, .controlCharacter), (#""a\r\nb""#, .controlCharacter), (#""\u0000""#, .controlCharacter),
            (#""a\u001b[31m""#, .controlCharacter), (#""\u007f""#, .controlCharacter), (#""a\u0085b""#, .controlCharacter),
            (#""\u009f""#, .controlCharacter),
            (#""""#, .blank), (#""  \n ""#, .blank), (#""\u00a0\u3000""#, .blank),
        ]
        for (value, error) in cases {
            let read = try Self.decode(#"{"description":\#(value),"photo":\#(Self.image(Self.photoFile))}"#)
            #expect(read.issues == [.description(error)], "\(value)")
            #expect(read.profile.description == nil)
            #expect(read.profile.photo.image != nil)
            // Dropped, so not written again.
            #expect(try StrictJSON.parse(read.profile.encoded())?.object?["description"] == nil)
        }
    }

    // MARK: Images

    static let invalidPhotos: [(String, String, EmbeddedImageError)] = [
        ("a string", #""x""#, .shape), ("null", "null", .shape), ("empty", "{}", .shape),
        ("no type", #"{"data":"_9j_2Q"}"#, .shape), ("type not text", #"{"type":7,"data":"_9j_2Q"}"#, .shape),
        ("no data", #"{"type":"image/jpeg"}"#, .shape), ("data not text", #"{"type":"image/jpeg","data":[1]}"#, .shape),
        ("padded", #"{"type":"image/jpeg","data":"_9j_2Q=="}"#, .encoding),
        ("the standard alphabet", #"{"type":"image/jpeg","data":"/9j/2Q"}"#, .encoding),
        ("trailing bits", #"{"type":"image/jpeg","data":"_9j_2R"}"#, .encoding),
        ("a space", #"{"type":"image/jpeg","data":"_9j_ 2Q"}"#, .encoding),
        ("no bytes", #"{"type":"image/jpeg","data":""}"#, .notJPEG),
        ("a PNG", image(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])), .notJPEG),
        ("truncated", image(photoFile.dropLast(2)), .malformedJPEG),
        ("131,073 bytes", image(JPEGFixture.jpeg(size: 131_073)), .tooManyBytes),
        ("arithmetic", image(JPEGFixture.jpeg(frame: JPEGFixture.frame(8, 8, marker: 0xC9))), .unsupportedFrame),
        ("Exif", image(JPEGFixture.jpeg(segments: [JPEGFixture.exif])), .metadata),
        ("a comment", image(JPEGFixture.jpeg(segments: [JPEGFixture.comment])), .metadata),
        ("513 pixels", image(JPEGFixture.jpeg(513, 513)), .dimensions),
        ("not square", image(JPEGFixture.jpeg(512, 511)), .notSquare),
    ]

    /// Every way a photo can be wrong leaves it absent, names why, and costs neither the banner, the description nor an
    /// unknown key.
    @Test func anInvalidImageIsDroppedAlone() throws {
        for (name, photo, error) in Self.invalidPhotos {
            let read = try Self.decode(#"{"photo":\#(photo),"banner":\#(Self.image(Self.bannerFile)),"description":"d","x":1}"#)
            #expect(read.issues == [.photo(error)], "\(name)")
            #expect(read.profile.photo == .absent, "\(name)")
            #expect(read.profile.banner.image != nil)
            #expect(read.profile.description == "d")
            #expect(read.profile.unknownKeys == ["x"])
            #expect(!AccountProfileIssue.photo(error).isKept)
            let again = try AccountProfile.decode(read.profile.encoded(), maxBytes: Self.maxBytes)
            #expect(again.profile == read.profile)
            #expect(again.issues.isEmpty)
        }
    }

    @Test func aBannerHasItsOwnLimits() throws {
        let cases: [(Data, EmbeddedImageError?)] = [
            (JPEGFixture.jpeg(1_500, 500, size: 262_144), nil), (JPEGFixture.jpeg(1, 500), nil),
            (JPEGFixture.jpeg(size: 262_145), .tooManyBytes), (JPEGFixture.jpeg(1_501, 1), .dimensions),
            (JPEGFixture.jpeg(1, 501), .dimensions),
        ]
        for (file, error) in cases {
            let read = try Self.decode(#"{"banner":\#(Self.image(file))}"#)
            #expect(read.issues == (error.map { [.banner($0)] } ?? []))
            #expect((read.profile.banner.image == nil) == (error != nil))
        }
    }

    /// All three fields wrong: the issues come in a fixed order.
    @Test func issuesAreInAFixedOrder() throws {
        let read = try Self.decode(#"{"photo":1,"description":1,"banner":1}"#)
        #expect(read.issues == [.description(.notText), .photo(.shape), .banner(.shape)])
        #expect(read.profile == AccountProfile())
    }

    /// An image in a later format is neither shown nor lost.
    @Test func anUnknownImageTypeIsKeptButNotShown() throws {
        let photo = #"{"data":{"tiles":[1.50,null,"a/b"]},"focus":[0.5,1e2],"type":"image/heic"}"#
        let read = try Self.decode(#"{"photo":\#(photo),"description":"old"}"#)
        #expect(read.issues == [.photo(.unsupportedType)])
        #expect(read.issues.first?.isKept == true)
        #expect(read.profile.photo.image == nil)
        guard case .unsupported(let image) = read.profile.photo else {
            Issue.record("the photo is not unsupported")
            return
        }
        #expect(image.type == "image/heic")
        var profile = read.profile
        profile.description = "new"
        #expect(String(decoding: try profile.encoded(), as: UTF8.self) == #"{"description":"new","photo":\#(photo)}"#)
        // It can be replaced and removed like any other.
        profile.photo = .image(try EmbeddedImage(jpeg: Self.photoFile))
        #expect(try AccountProfile.decode(profile.encoded(), maxBytes: Self.maxBytes).issues.isEmpty)
        profile.photo = .absent
        #expect(try profile.encoded() == Data(#"{"description":"new"}"#.utf8))
    }

    /// Types are compared as they are written, so another spelling is another type.
    @Test func aTypeInAnotherSpellingIsUnknown() throws {
        for type in ["image/JPEG", "image/jpg", ""] {
            let read = try Self.decode(#"{"banner":{"type":"\#(type)","data":"_9j_2Q"}}"#)
            #expect(read.issues == [.banner(.unsupportedType)])
        }
    }

    /// A later version may add a key to a JPEG's object, so one doesn't cost the image and is kept with it.
    @Test func otherKeysOfAnImageAreKeptWithIt() throws {
        let read = try Self.decode(#"{"photo":\#(Self.image(Self.photoFile, extra: #","alt":"Me","focus":{"y":0.50,"x":1}"#))}"#)
        #expect(read.issues.isEmpty)
        let image = try #require(read.profile.photo.image)
        #expect(image.unknownKeys == ["alt", "focus"])
        #expect(String(decoding: try read.profile.encoded(), as: UTF8.self)
            == #"{"photo":{"alt":"Me","data":"\#(Base64URL.encode(Self.photoFile))","focus":{"x":1,"y":0.50},"type":"image/jpeg"}}"#)
    }

    // MARK: Unknown keys

    @Test func unknownKeysAreKept() throws {
        let read = try Self.decode(#"{"zeta":[1,{"b":[],"a":{}}],"links":["https://example.com/a"],"Photo":null,"description":"d"}"#)
        #expect(read.issues.isEmpty)
        #expect(read.profile.unknownKeys == ["Photo", "links", "zeta"])
        #expect(String(decoding: try read.profile.encoded(), as: UTF8.self)
            == #"{"Photo":null,"description":"d","links":["https://example.com/a"],"zeta":[1,{"a":{},"b":[]}]}"#)
    }

    // MARK: Refusals

    @Test func decodingRefusesOnlyWhatIsNotOneBoundedObject() throws {
        for json in ["[]", "null", "\"\"", "", "{} {}", "{\"a\":1,\"a\":1}", "{\"x\":{\"a\":1,\"\\u0061\":1}}", "\u{FEFF}{}", "{\"x\":01}"] {
            #expect(throws: AccountProfileError.malformed, "\(json)") { try Self.decode(json) }
        }
        #expect(throws: Never.self) { try AccountProfile.decode(Data("{}  ".utf8), maxBytes: 4) }
        #expect(throws: AccountProfileError.tooLarge) { try AccountProfile.decode(Data("{}  ".utf8), maxBytes: 3) }
    }

    /// A field a reader would drop is an error to write, not a silent loss.
    @Test func encodingRefusesAnInvalidField() throws {
        let wide = try EmbeddedImage(jpeg: JPEGFixture.jpeg(300, 100))
        let large = try EmbeddedImage(jpeg: JPEGFixture.jpeg(512, 512, size: 262_145))
        let cases: [(AccountProfile, AccountProfileIssue)] = [
            (AccountProfile(description: ""), .description(.blank)),
            (AccountProfile(description: "a\rb"), .description(.controlCharacter)),
            (AccountProfile(description: String(repeating: "a", count: 1_001)), .description(.tooLong)),
            (AccountProfile(photo: wide), .photo(.notSquare)),
            (AccountProfile(photo: large), .photo(.tooManyBytes)),
            (AccountProfile(banner: large), .banner(.tooManyBytes)),
        ]
        for (profile, issue) in cases {
            #expect(throws: AccountProfileError.field(issue)) { try profile.encoded() }
        }
        #expect(throws: ProfileDescriptionError.tooLong) {
            try AccountProfile.check(description: String(repeating: "a", count: 1_001))
        }
    }
}

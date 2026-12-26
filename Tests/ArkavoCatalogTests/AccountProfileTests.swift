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
        try decode(Data(json.utf8))
    }

    /// Decodes a profile this version can read.
    static func decode(_ json: Data) throws -> (profile: AccountProfile, issues: [AccountProfileIssue]) {
        let read = try AccountProfile.decode(json, maxBytes: maxBytes)
        return (try #require(read.profile.value), read.issues)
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
        #expect(try AccountProfile.decode(data, maxBytes: data.count).profile == .profile(profile))
        let read = try Self.decode(data)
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
        #expect(try Self.decode(escaped.encoded()).profile == escaped)
    }

    // MARK: Descriptions

    @Test func descriptionsThatAreKept() throws {
        let texts = [
            String(repeating: "a", count: 1_000), String(repeating: "é", count: 500), "  spaced \n", "\n.", "a\u{2028}b",
            // Default-ignorable characters among ones that can be seen: directional marks, a non-joiner in Persian and in
            // Devanagari, a soft hyphen, and emoji made with a joiner, a variation selector and tags.
            "\u{5E9}\u{5DC} \u{200F}(1)\u{200E} \u{645}\u{61C}", "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}",
            "\u{915}\u{94D}\u{200C}\u{937}", "co\u{AD}op", "\u{1F469}\u{200D}\u{1F3A4}", "\u{2764}\u{FE0F}",
            "\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}",
            // Next to the ranges of bidirectional controls.
            "a\u{2029}b\u{202F}c", "a\u{2065}b\u{206A}c",
            // What can't be seen on its own is kept beside what can.
            "a\u{2800}\u{FFF9}\u{1D159}\u{E000}\u{10FFFD}\u{1FFFF}",
            // The neighbors of those, and code points that no Unicode version has assigned yet or only a recent one has.
            "\u{2801}", "\u{FFFC}", "\u{FFFD}", "\u{1D158}", "\u{FDCF}", "\u{378}", "\u{1FAEA}",
        ]
        for text in texts {
            let read = try Self.decode(AccountProfile(description: text).encoded())
            #expect(read.profile.description?.utf8.elementsEqual(text.utf8) == true)
            #expect(read.issues.isEmpty)
        }
    }

    @Test func descriptionsThatAreDropped() throws {
        var cases: [(String, ProfileDescriptionError)] = [
            ("7", .notText), ("null", .notText), (#"["a"]"#, .notText),
            ("\"\(String(repeating: "a", count: 1_001))\"", .tooLong),
            ("\"\(String(repeating: "é", count: 501))\"", .tooLong),
            (#""a\tb""#, .controlCharacter), (#""a\r\nb""#, .controlCharacter), (#""\u0000""#, .controlCharacter),
            (#""a\u001b[31m""#, .controlCharacter), (#""\u007f""#, .controlCharacter), (#""a\u0085b""#, .controlCharacter),
            (#""\u009f""#, .controlCharacter),
            (#""""#, .blank), (#""  \n ""#, .blank), (#""\u00a0\u3000""#, .blank),
            (#"" \u200b\n\u2060 ""#, .blank), (#""\udb40\udc67\udb40\udc7f""#, .blank),
            (#""\ufffe\uffff""#, .blank), (#""\ufdd0\ufdef""#, .blank),
        ]
        // Default-ignorable characters with nothing to see: zero-width, joiners, marks, a soft hyphen, fillers, variation
        // selectors.
        for scalar in [0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0x200E, 0x200F, 0x061C, 0x00AD, 0x034F, 0x180E, 0x115F, 0x3164,
                       0xFFA0, 0xFE0E, 0xFE0F] {
            cases.append(("\"\(Self.escaped(scalar))\"", .blank))
        }
        // A braille blank, annotation controls, a notehead that is not drawn, private-use characters and noncharacters.
        for text in ["\u{2800}", "\u{FFF9}\u{FFFA}\u{FFFB}", "\u{1D159}", "\u{E000}", "\u{F8FF}", "\u{F0000}\u{10FFFD}",
                     "\u{1FFFE}\u{10FFFF}", " \u{2800}\n\u{200B}\u{E001}"] {
            cases.append(("\"\(text.replacingOccurrences(of: "\n", with: "\\n"))\"", .blank))
        }
        // Bidirectional controls, with text around them or alone.
        for scalar in Array(0x202A...0x202E) + Array(0x2066...0x2069) {
            cases.append(("\"abc\(Self.escaped(scalar))def\"", .controlCharacter))
            cases.append(("\"\(Self.escaped(scalar))\"", .controlCharacter))
        }
        for (value, error) in cases {
            let read = try Self.decode(#"{"description":\#(value),"photo":\#(Self.image(Self.photoFile))}"#)
            #expect(read.issues == [.description(error)], "\(value)")
            #expect(read.profile.description == nil)
            #expect(read.profile.photo.image != nil)
            // Dropped, so not written again.
            #expect(try StrictJSON.parse(read.profile.encoded())?.object?["description"] == nil)
        }
    }

    /// `é` as one scalar and as two are equal strings and different descriptions.
    @Test func descriptionsAreComparedByTheirBytes() throws {
        let one = AccountProfile(description: "caf\u{E9}"), two = AccountProfile(description: "cafe\u{301}")
        #expect(one.description == two.description)
        #expect(one != two)
        #expect(one == AccountProfile(description: "caf\u{E9}"))
        #expect(AccountProfile(description: "") != AccountProfile())
        let read = try Self.decode(two.encoded()).profile
        #expect(read == two)
        #expect(read != one)
        #expect(try one.encoded() != two.encoded())
    }

    /// The scalar as a JSON escape of four digits.
    static func escaped(_ scalar: Int) -> String {
        let digits = String(scalar, radix: 16)
        return "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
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
        ("a color profile", image(JPEGFixture.jpeg(segments: [JPEGFixture.icc])), .metadata),
        ("a thumbnail", image(JPEGFixture.jpeg(segments: [JPEGFixture.jfif(1, 1, pixels: [7, 7, 7])])), .metadata),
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
            let again = try Self.decode(read.profile.encoded())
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
        #expect(try Self.decode(profile.encoded()).issues.isEmpty)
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

    // MARK: Critical keys

    /// Malformed `critical` lists for a profile of `description`, `photo` and `x`.
    static let malformedCritical = [
        #""x""#, "null", "{}", "7", #"["absent"]"#, #"["banner"]"#, #"["critical"]"#, #"["description","description"]"#,
        #"["photo","ph\u006fto"]"#, "[7]", "[null]", #"[["x"]]"#, #"["Description"]"#,
        // Its form is checked before what it names.
        #"["x",7]"#, #"["x","x"]"#, #"["x","critical"]"#,
    ]

    /// A key this version doesn't know, or a list it can't read, makes the whole profile unsupported: nothing of it is
    /// shown, even what looks valid, no field is judged, and every value is kept.
    @Test func aProfileThatCannotBeReadIsKeptWhole() throws {
        let lists = [(#"["x"]"#, AccountProfileIssue.unsupportedCritical(0)), (#"["photo","x","description"]"#, .unsupportedCritical(1))]
            + Self.malformedCritical.map { ($0, .critical) }
        for (list, issue) in lists {
            let read = try AccountProfile.decode(Data(#"{"x":{"b":1.50,"a":"\u0041"},"photo":7,"description":"d","critical":\#(list)}"#.utf8),
                                                 maxBytes: Self.maxBytes)
            #expect(read.issues == [issue], "\(list)")
            #expect(issue.isKept)
            #expect(read.profile.value == nil)
            // A caller that doesn't ask why sees nothing of it.
            #expect(read.profile.value?.description == nil)
            #expect(read.profile.value?.photo.image == nil)
            #expect(read.profile.value?.banner.image == nil)
            guard case .unsupported(let profile) = read.profile else {
                Issue.record("\(list) is not unsupported")
                continue
            }
            let kept = list.replacingOccurrences(of: #"\u006f"#, with: "o")
            #expect(String(decoding: profile.encoded(), as: UTF8.self)
                == #"{"critical":\#(kept),"description":"d","photo":7,"x":{"a":"A","b":1.50}}"#)
            #expect(try AccountProfile.decode(profile.encoded(), maxBytes: Self.maxBytes).profile == read.profile)
        }
    }

    /// `critical` may name the keys this version knows. It is kept, sorted, and stops naming a key that goes.
    @Test func criticalMayNameTheKnownKeys() throws {
        let photo = Self.image(Self.photoFile), banner = #"{"type":"image/avif"}"#
        let read = try Self.decode(#"{"photo":\#(photo),"description":"d","banner":\#(banner),"critical":["photo","description","banner"]}"#)
        #expect(read.issues == [.banner(.unsupportedType)])
        #expect(read.profile.unknownKeys.isEmpty)
        func critical(_ profile: AccountProfile) throws -> StrictJSON? {
            try StrictJSON.parse(profile.encoded())?.object?["critical"]
        }
        var profile = read.profile
        #expect(try critical(profile) == .array([.string("banner"), .string("description"), .string("photo")]))
        #expect(try Self.decode(profile.encoded()).profile == profile)
        profile.banner = .absent
        #expect(try critical(profile) == .array([.string("description"), .string("photo")]))
        profile.photo = .absent
        profile.description = nil
        #expect(try profile.encoded() == Data("{}".utf8))
        #expect(try Self.decode(#"{"critical":[]}"#).profile == AccountProfile())
        // A field that is left out is no longer there to name.
        let dropped = try Self.decode(#"{"description":"","photo":7,"banner":7,"critical":["photo","description","banner"]}"#)
        #expect(dropped.issues == [.description(.blank), .photo(.shape), .banner(.shape)])
        #expect(try dropped.profile.encoded() == Data("{}".utf8))
    }

    // MARK: Refusals

    @Test func decodingRefusesOnlyWhatIsNotOneBoundedObject() throws {
        for json in ["[]", "null", "\"\"", "", "{} {}", "{\"a\":1,\"a\":1}", "{\"x\":{\"a\":1,\"\\u0061\":1}}", "\u{FEFF}{}", "{\"x\":01}",
                     Self.nested(32)] {
            #expect(throws: AccountProfileError.malformed, "\(json)") { try Self.decode(json) }
        }
        #expect(AccountProfile.maxDepth == 31)
        #expect(try Self.decode(Self.nested(31)).profile.unknownKeys == ["x"])
        #expect(throws: Never.self) { try AccountProfile.decode(Data("{}  ".utf8), maxBytes: 4) }
        #expect(throws: AccountProfileError.tooLarge) { try AccountProfile.decode(Data("{}  ".utf8), maxBytes: 3) }
    }

    /// A profile of `levels` nested objects and arrays, itself the first.
    static func nested(_ levels: Int) -> String {
        #"{"x":"# + String(repeating: "[", count: levels - 1) + String(repeating: "]", count: levels - 1) + "}"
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

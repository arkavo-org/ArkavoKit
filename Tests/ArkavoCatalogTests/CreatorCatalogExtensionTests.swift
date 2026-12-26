import CryptoKit
import Foundation
import OpenTDFKit
import Testing
@testable import ArkavoCatalog

/// The parts of a `/2` document beyond `schema`, `owner` and `entries`: the profile, keys this version doesn't know, and
/// `critical`.
struct CreatorCatalogExtensionTests {
    static let owner = CreatorCatalogTests.owner
    static let entry = #"{"contentID":"rec-a","metadata":"enRkZg","payloadHash":"\#(String(repeating: "1", count: 64))","payloadSize":7342067,"version":1}"#

    /// A document of `entries` and `members`, which are written as given.
    static func document(_ members: String = "", entries: String = entry) -> Data {
        let more = members.isEmpty ? "" : ",\(members)"
        return Data(#"{"schema":"arkavo.creator-catalog/2","owner":"\#(owner)","entries":[\#(entries)]\#(more)}"#.utf8)
    }

    /// The document as it is written: `members` sorted into place among `entries`, `owner` and `schema`.
    static func canonical(before: String = "", middle: String = "", after: String = "", entries: String = entry) -> String {
        #"{\#(before)"entries":[\#(entries)],"owner":"\#(owner)",\#(middle)"schema":"arkavo.creator-catalog/2"\#(after)}"#
    }

    static func error(_ data: Data) -> CreatorCatalogError? {
        do {
            _ = try CreatorCatalog.decode(data)
            return nil
        } catch {
            return error
        }
    }

    // MARK: Documents without them

    /// The bytes `JSONEncoder` makes of the three required keys, which every document written before this version has.
    static func documentOfThreeKeys(_ catalog: CreatorCatalog) throws -> Data {
        struct Document: Encodable {
            struct Entry: Encodable {
                let contentID: String, version: UInt64, payloadHash: String, payloadSize: UInt64, metadata: String
            }
            let schema = "arkavo.creator-catalog/2"
            let owner: String
            let entries: [Entry]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Document(owner: catalog.owner, entries: catalog.entries.map {
            Document.Entry(contentID: $0.contentID, version: $0.version, payloadHash: $0.payloadHash,
                           payloadSize: $0.payloadSize, metadata: Base64URL.encode($0.metadata))
        }))
    }

    @Test func aDocumentOfThreeKeysIsWrittenAsItAlwaysWas() throws {
        let vectors = CatalogVectorTests.vectors.filter { $0.kind == "document" && $0.valid }.filter {
            Set((StrictJSON.parse($0.bytes)?.object ?? [:]).keys) == ["schema", "owner", "entries"]
        }
        #expect(vectors.count >= 14)
        for vector in vectors {
            let catalog = try CreatorCatalog.decode(vector.bytes)
            #expect(catalog.profile == .absent)
            #expect(catalog.issues.isEmpty)
            #expect(catalog.unknownKeys.isEmpty)
            let old = try Self.documentOfThreeKeys(catalog)
            #expect(try catalog.encoded() == old, "\(vector.name)")
            #expect(try CreatorCatalog.decode(old).encoded() == old)
            #expect(catalog.encodedSize == old.count)
        }
    }

    // MARK: The profile

    @Test func aCatalogCarriesAProfile() throws {
        var catalog = CreatorCatalog(owner: Self.owner, entries: [CreatorCatalogTests.entry()])
        let without = catalog.encodedSize
        let profile = try AccountProfileTests.full()
        try catalog.setProfile(profile)
        let data = try catalog.encoded()
        let json = String(decoding: try profile.encoded(), as: UTF8.self)
        #expect(String(decoding: data, as: UTF8.self) == Self.canonical(middle: #""profile":\#(json),"#))
        let read = try CreatorCatalog.decode(data, owner: Self.owner)
        #expect(read == catalog)
        #expect(read.profile == .profile(profile))
        #expect(read.issues.isEmpty)
        // What an app adds up before it writes: the object, its key, a colon and a comma.
        #expect(catalog.encodedSize == data.count)
        #expect(data.count == without + profile.encodedSize + 11)
    }

    @Test func aCatalogOfNoEntriesMayHaveAProfile() throws {
        var catalog = CreatorCatalog(owner: Self.owner)
        try catalog.setProfile(AccountProfile(description: "Hello"))
        let data = try catalog.encoded()
        #expect(String(decoding: data, as: UTF8.self)
            == Self.canonical(middle: #""profile":{"description":"Hello"},"#, entries: ""))
        let read = try CreatorCatalog.decode(data)
        #expect(read == catalog)
        #expect(read.entries.isEmpty)
        #expect(read.profile.value?.description == "Hello")
        #expect(String(decoding: try read.encodedIndex(), as: UTF8.self) == "[]")
        #expect(try read.canonicalIndexHash() == CreatorCatalogTests.emptyIndexHash)
    }

    /// Whatever is a profile on its own is one in a catalog: the depth it may have leaves room for the document's level.
    @Test func whatIsReadAloneFitsInACatalog() throws {
        let alone = try AccountProfileTests.decode(AccountProfileTests.nested(AccountProfile.maxDepth)).profile
        var catalog = CreatorCatalog(owner: Self.owner, entries: [CreatorCatalogTests.entry()])
        try catalog.setProfile(alone)
        #expect(try CreatorCatalog.decode(catalog.encoded()).profile == .profile(alone))
        // The same inside an image's object, which starts a level deeper.
        let image = AccountProfileTests.image(AccountProfileTests.photoFile, extra: #","x":\#(String(repeating: "[", count: 29))\#(String(repeating: "]", count: 29))"#)
        try catalog.setProfile(try AccountProfileTests.decode(#"{"photo":\#(image)}"#).profile)
        #expect(try CreatorCatalog.decode(catalog.encoded()) == catalog)

        // A deeper one can't be read, so this one is made without its reader. The catalog stays as it was.
        let object = try #require(StrictJSON.parse(Data(AccountProfileTests.nested(32).utf8))?.object)
        let deep = try #require(AccountProfile.decode(object).profile.value)
        let before = catalog
        #expect(throws: AccountProfileError.malformed) { try deep.encoded() }
        #expect(throws: CreatorCatalogError.profileTooDeep) { try catalog.setProfile(deep) }
        #expect(catalog == before)
    }

    /// An empty profile is not the same as none, and is written back as it was read.
    @Test func anEmptyProfileIsKept() throws {
        let read = try CreatorCatalog.decode(Self.document(#""profile":{}"#))
        #expect(read.profile == .profile(AccountProfile()))
        #expect(String(decoding: try read.encoded(), as: UTF8.self) == Self.canonical(middle: #""profile":{},"#))
    }

    /// What is wrong with a profile costs neither the catalog nor the rest of the profile, and is not written again.
    @Test func anInvalidProfileNeverCostsTheCatalog() throws {
        for value in ["null", "7", "\"me\"", "[]", "true"] {
            let read = try CreatorCatalog.decode(Self.document(#""profile":\#(value)"#))
            #expect(read.entries == [CreatorCatalogTests.entry()])
            #expect(read.profile == .absent)
            #expect(read.issues == [.profileNotAnObject])
            #expect(String(decoding: try read.encoded(), as: UTF8.self) == Self.canonical())
        }
        for (name, photo, error) in AccountProfileTests.invalidPhotos {
            let read = try CreatorCatalog.decode(Self.document(#""profile":{"photo":\#(photo),"description":"d","x":[1]}"#))
            #expect(read.entries == [CreatorCatalogTests.entry()], "\(name)")
            #expect(read.issues == [.profile(.photo(error))], "\(name)")
            #expect(read.profile.value?.photo == .absent)
            #expect(String(decoding: try read.encoded(), as: UTF8.self)
                == Self.canonical(middle: #""profile":{"description":"d","x":[1]},"#))
        }
    }

    @Test func anUnsupportedImageSurvivesAnUpdate() throws {
        let photo = #"{"data":"AAAA","quality":0.90,"type":"image/avif"}"#
        var catalog = try CreatorCatalog.decode(Self.document(#""profile":{"photo":\#(photo)}"#))
        #expect(catalog.issues == [.profile(.photo(.unsupportedType))])
        catalog.remove(contentID: "rec-a")
        var profile = try #require(catalog.profile.value)
        profile.description = "d"
        try catalog.setProfile(profile)
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self)
            == Self.canonical(middle: #""profile":{"description":"d","photo":\#(photo)},"#, entries: ""))
    }

    /// A profile a later version wrote for later readers never costs the catalog, is kept through an update byte for byte,
    /// and is told from no profile. Setting or removing the profile leaves it alone until it is discarded by name.
    @Test func anUnsupportedProfileIsReplacedOnlyOnPurpose() throws {
        let object = #"{"critical":["x"],"description":"d","photo":{"type":7},"x":[1.0]}"#
        let text = Self.canonical(before: #""critical":["profile"],"#, middle: #""profile":\#(object),"#)
        var catalog = try CreatorCatalog.decode(Data(text.utf8))
        #expect(catalog.entries == [CreatorCatalogTests.entry()])
        #expect(catalog.issues == [.profile(.unsupportedCritical(0))])
        #expect(catalog.profile != .absent)
        #expect(catalog.profile.value == nil)
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self) == text)

        for profile in [AccountProfile(description: "new"), nil] {
            #expect(throws: CreatorCatalogError.unsupportedProfile) { try catalog.setProfile(profile) }
        }
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self) == text)
        catalog.remove(contentID: "rec-a")
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self)
            == Self.canonical(before: #""critical":["profile"],"#, middle: #""profile":\#(object),"#, entries: ""))

        catalog.discardUnsupportedProfile()
        #expect(catalog.profile == .absent)
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self) == Self.canonical(entries: ""))
        try catalog.setProfile(AccountProfile(description: "new"))
        // Only an unsupported profile is discarded.
        catalog.discardUnsupportedProfile()
        #expect(catalog.profile.value?.description == "new")
        try catalog.setProfile(AccountProfile(description: "newer"))
        #expect(catalog.profile.value?.description == "newer")
    }

    @Test func aMalformedCriticalInAProfileNeverCostsTheCatalog() throws {
        for list in AccountProfileTests.malformedCritical {
            let read = try CreatorCatalog.decode(Self.document(#""profile":{"description":"d","photo":{},"x":1,"critical":\#(list)}"#))
            #expect(read.issues == [.profile(.critical)], "\(list)")
            #expect(read.entries == [CreatorCatalogTests.entry()])
            guard case .unsupported = read.profile else {
                Issue.record("\(list) is not unsupported")
                continue
            }
            #expect(try CreatorCatalog.decode(read.encoded()) == read)
        }
    }

    @Test func encodingRefusesAProfileAReaderWouldChange() throws {
        var catalog = CreatorCatalog(owner: Self.owner, entries: [CreatorCatalogTests.entry()])
        try catalog.setProfile(AccountProfile(description: "\t"))
        #expect(throws: CreatorCatalogError.profile(.description(.controlCharacter))) { try catalog.encoded() }
        #expect(throws: CreatorCatalogError.profile(.description(.controlCharacter))) { try catalog.encodedIndex() }
        try catalog.setProfile(AccountProfile(photo: try EmbeddedImage(jpeg: JPEGFixture.jpeg(10, 20))))
        #expect(throws: CreatorCatalogError.profile(.photo(.notSquare))) { try catalog.encoded() }
        // The document's own errors come first, as they do when it is read.
        catalog.upsert(CreatorCatalogTests.entry(version: 0))
        #expect(throws: CreatorCatalogError.version(0)) { try catalog.encoded() }
    }

    // MARK: Unknown keys

    /// Every kind of JSON value, with number forms and escapes a decoder would normalize.
    static let unknownValue = #"{"a":[1,-0,1.0,1e2,1E+2,123456789012345678901234567890,0.10],"b":{"":null,"A":{"z":[],"é":{}}},"c":[true,false,null],"d":"tab\t slash/ quote\" back\\ nul\u0000 esc\u001b — 🎥 é"}"#

    @Test func unknownKeysSurviveAnUpdate() throws {
        let members = #""zz":\#(Self.unknownValue),"links" : [ 1 , { "b" : 1, "a" : "\u0041\/" } ],"Aa":0,"profile":{"later":\#(Self.unknownValue)}"#
        var catalog = try CreatorCatalog.decode(Self.document(members))
        #expect(catalog.unknownKeys == ["Aa", "links", "zz"])
        #expect(catalog.profile.value?.unknownKeys == ["later"])
        #expect(catalog.issues.isEmpty)
        func expected(entries: String) -> String {
            #"{"Aa":0,"entries":[\#(entries)],"links":[1,{"a":"A/","b":1}],"owner":"\#(Self.owner)","profile":{"later":\#(Self.unknownValue)},"schema":"arkavo.creator-catalog/2","zz":\#(Self.unknownValue)}"#
        }
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self) == expected(entries: Self.entry))
        catalog.upsert(CreatorCatalogTests.entry("rec-b"))
        catalog = try CreatorCatalog.decode(catalog.encoded())
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self)
            == expected(entries: Self.entry + "," + Self.entry.replacingOccurrences(of: "rec-a", with: "rec-b")))
        catalog.remove(contentID: "rec-a")
        catalog.remove(contentID: "rec-b")
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self) == expected(entries: ""))
        #expect(StrictJSON.parse(try catalog.encoded())?.object?["zz"] == StrictJSON.parse(Data(Self.unknownValue.utf8)))
    }

    /// Two catalogs that differ only in a key neither knows are different documents.
    @Test func unknownKeysCountInEquality() throws {
        let one = try CreatorCatalog.decode(Self.document(#""x":1"#))
        #expect(try one == CreatorCatalog.decode(Self.document(#""x": 1"#)))
        #expect(try one != CreatorCatalog.decode(Self.document(#""x":1.0"#)))
        #expect(try one != CreatorCatalog.decode(Self.document()))
    }

    /// An entry and an index entry stay exactly as they were: only the document and its profile may grow.
    @Test func entriesTakeNoOtherKey() {
        #expect(Self.error(Self.document(entries: Self.entry.replacingOccurrences(of: "{", with: #"{"x":1,"#))) == .entryKeys(0))
    }

    @Test func aRequiredKeyIsStillRequired() {
        for key in ["schema", "owner", "entries"] {
            let text = String(decoding: Self.document(#""x":1"#), as: UTF8.self)
            #expect(Self.error(Data(text.replacingOccurrences(of: "\"\(key)\"", with: "\"\(key)2\"").utf8)) == .keys)
        }
    }

    @Test func badJSONInAnUnknownKeyRefusesTheDocument() {
        let nested = { (depth: Int) in String(repeating: "[", count: depth) + String(repeating: "]", count: depth) }
        for value in [#"{"a":1,"a":1}"#, #"{"a":1,"\u0061":2}"#, "01", "+1", "NaN", ".5", #""\ud800""#, "[1,]", nested(32),
                      nested(200_000), String(repeating: #"{"a":"#, count: 32) + "1" + String(repeating: "}", count: 32)] {
            #expect(Self.error(Self.document(#""x":\#(value)"#)) == .malformed, "\(value.prefix(40))")
            #expect(Self.error(Self.document(#""profile":{"x":\#(value)}"#)) == .malformed, "\(value.prefix(40))")
        }
        // The document is the first of 32 levels, and the profile the second.
        #expect(Self.error(Self.document(#""x":\#(nested(31))"#)) == nil)
        #expect(Self.error(Self.document(#""profile":{"x":\#(nested(30))}"#)) == nil)
        #expect(Self.error(Self.document(#""profile":{"x":\#(nested(31))}"#)) == .malformed)
    }

    // MARK: Critical keys

    @Test func criticalStopsAReaderThatDoesNotKnowTheKey() {
        #expect(Self.error(Self.document(#""later":1,"critical":["later"]"#)) == .unsupportedCritical(0))
        #expect(Self.error(Self.document(#""later":1,"profile":{},"critical":["profile","later"]"#)) == .unsupportedCritical(1))
        // Before anything a new rule might have changed, but after the schema.
        #expect(Self.error(Self.document(#""later":1,"critical":["later"]"#, entries: "7")) == .unsupportedCritical(0))
        let other = String(decoding: Self.document(#""later":1,"critical":["later"]"#), as: UTF8.self)
            .replacingOccurrences(of: "catalog/2", with: "catalog/3")
        #expect(Self.error(Data(other.utf8)) == .schema)
        // The reader that also checks the owner passes it on as it is, so an app can tell it from every other fault.
        #expect(throws: CatalogDocumentError.invalid(.unsupportedCritical(0))) {
            try CreatorCatalog.decode(Self.document(#""later":1,"critical":["later"]"#), owner: Self.owner)
        }
    }

    @Test func criticalIsAListOfTheDocumentsOtherKeys() {
        let lists = [
            #""profile""#, "null", "{}", "7", #"["absent"]"#, #"["schema"]"#, #"["owner"]"#, #"["entries"]"#, #"["critical"]"#,
            #"["profile","profile"]"#, #"["profile","pro\u0066ile"]"#, "[7]", "[null]", #"[["profile"]]"#, #"["Profile"]"#,
            // Its form is checked before what it names.
            #"["later",7]"#, #"["later","later"]"#,
        ]
        for list in lists {
            #expect(Self.error(Self.document(#""profile":{},"later":1,"critical":\#(list)"#)) == .critical, "\(list)")
        }
    }

    @Test func aCriticalProfileIsReadAndStaysCritical() throws {
        let text = Self.canonical(before: #""critical":["profile"],"#, middle: #""profile":{"description":"d"},"#)
        var catalog = try CreatorCatalog.decode(Data(text.utf8))
        #expect(catalog.profile.value?.description == "d")
        #expect(catalog.unknownKeys.isEmpty)
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self) == text)
        #expect(try catalog != CreatorCatalog.decode(Self.document(#""profile":{"description":"d"}"#)))
        // Without the key, `critical` can't name it, and one that names nothing is not written.
        try catalog.setProfile(nil)
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self) == Self.canonical())
        let none = try CreatorCatalog.decode(Self.document(#""critical":[]"#))
        #expect(String(decoding: try none.encoded(), as: UTF8.self) == Self.canonical())
        // Naming the profile doesn't change what its own faults cost.
        let dropped = try CreatorCatalog.decode(Self.document(#""profile":7,"critical":["profile"]"#))
        #expect(dropped.issues == [.profileNotAnObject])
        #expect(String(decoding: try dropped.encoded(), as: UTF8.self) == Self.canonical())
    }

    // MARK: The index

    /// The index a pointer signs covers the entries alone.
    @Test func theIndexIgnoresTheProfileAndUnknownKeys() throws {
        let plain = try CreatorCatalog.decode(Self.document())
        let pointer = try CreatorCatalogTests.pointer2(indexHash: plain.canonicalIndexHash())
        for members in [#""profile":{"x":1,"critical":["x"]}"#, #""profile":{"description":"d"}"#, #""x":{"entries":[]}"#, #""profile":{"x":1},"critical":["profile"]"#,
                        #""profile":7"#] {
            let catalog = try CreatorCatalog.decode(Self.document(members))
            #expect(try catalog.canonicalIndexHash() == plain.canonicalIndexHash())
            #expect(try catalog.encodedIndex() == plain.encodedIndex())
            #expect(throws: Never.self) { try catalog.checkIndexHash(against: pointer) }
        }
    }

    // MARK: Size

    /// Entries with the largest metadata, as many as fit, then one whose metadata brings the document to `size` or up to 3
    /// bytes less, base64url growing by 4 for 3.
    static func catalog(filling size: Int, profile: AccountProfile? = nil) throws -> CreatorCatalog {
        var catalog = CreatorCatalog(owner: owner)
        try catalog.setProfile(profile)
        func upsert(_ index: Int, metadata: Int) {
            catalog.upsert(CreatorCatalog.Entry(contentID: "rec-\(1_000 + index)", version: 1, payloadHash: CreatorCatalogTests.hex(index),
                                                payloadSize: 1, metadata: Data(count: metadata)))
        }
        let empty = catalog.encodedSize
        upsert(0, metadata: CreatorCatalog.maxMetadataSize)
        let index = (size - empty) / (catalog.encodedSize - empty + 1)
        for index in 1..<index { upsert(index, metadata: CreatorCatalog.maxMetadataSize) }
        upsert(index, metadata: 3)
        upsert(index, metadata: 3 + (size - catalog.encodedSize) / 4 * 3)
        return catalog
    }

    @Test func aFullProfileLeavesRoomForTheRest() throws {
        let profile = AccountProfile(description: String(repeating: "d", count: 1_000),
                                     photo: try EmbeddedImage(jpeg: JPEGFixture.jpeg(512, 512, size: 131_072)),
                                     banner: try EmbeddedImage(jpeg: JPEGFixture.jpeg(1_500, 500, size: 262_144)))
        var catalog = try Self.catalog(filling: CreatorCatalog.maxEncodedBytes, profile: profile)
        #expect((CreatorCatalog.maxEncodedBytes - 3...CreatorCatalog.maxEncodedBytes).contains(try catalog.encoded().count))
        // One more entry, or without the profile a much larger one, decides.
        catalog.upsert(CreatorCatalogTests.entry())
        #expect(throws: CreatorCatalogError.tooLarge) { try catalog.encoded() }
        #expect(throws: CreatorCatalogError.tooLarge) { try catalog.encodedIndex() }
        #expect(catalog.encodedSize > CreatorCatalog.maxEncodedBytes)
        try catalog.setProfile(nil)
        #expect(try catalog.encoded().count < CreatorCatalog.maxEncodedBytes - 500_000)
    }

    /// A reader takes a document up to the envelope's own limit, and can check its index, though none that large is written.
    @Test func aReaderTakesMoreThanAWriterWrites() throws {
        let catalog = try Self.catalog(filling: CreatorCatalog.maxDocumentBytes)
        let data = try Self.documentOfThreeKeys(catalog)
        #expect((CreatorCatalog.maxDocumentBytes - 3...CreatorCatalog.maxDocumentBytes).contains(data.count))
        let read = try CreatorCatalog.decode(data)
        #expect(read == catalog)
        #expect(throws: CreatorCatalogError.tooLarge) { try read.encoded() }
        #expect(throws: Never.self) {
            try read.checkIndexHash(against: CreatorCatalogTests.pointer2(indexHash: read.canonicalIndexHash()))
        }
        let unknown = #""x":"\#(String(repeating: "a", count: CreatorCatalog.maxDocumentBytes))""#
        #expect(Self.error(Self.document(unknown)) == .tooLarge)
    }

    /// `payload` sealed as the envelope and metadata TDFs are: one segment, one ML-KEM-1024 key access object.
    static func seal(_ payload: Data, attributes: [String], mimeType: String) throws -> Data {
        let header: [UInt8] = [0x30, 0x82, 0x06, 0x32, 0x30, 0x0B, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x04,
                               0x03, 0x03, 0x82, 0x06, 0x21, 0x00]
        let key = Data(header) + (try MLKEM1024.PrivateKey()).publicKey.rawRepresentation
        let items = attributes.map { #"{"attribute":"\#($0)"}"# }.joined(separator: ",")
        let policy = #"{"uuid":"\#(CatalogPublicationCheckTests.envelopeID)","body":{"dataAttributes":[\#(items)],"dissem":[]}}"#
        let configuration = TDFEncryptionConfiguration(
            kas: TDFKasInfo(url: try #require(URL(string: "https://kas.example.com/kas")),
                            publicKeyPEM: "-----BEGIN PUBLIC KEY-----\n\(key.base64EncodedString())\n-----END PUBLIC KEY-----",
                            kid: "mlkem-key-1", keyType: .mlkem1024),
            policy: try TDFPolicy(json: Data(policy.utf8)), mimeType: mimeType)
        return try TDFEncryptor().encrypt(plaintext: payload, configuration: configuration).container.serializedData()
    }

    /// The largest document written, sealed as an envelope, is within the envelope's limit with room for a longer policy or
    /// a second key access object.
    @Test func theLargestDocumentFitsItsEnvelope() throws {
        #expect(CreatorCatalog.maxEncodedBytes == 4_177_920)
        let envelope = try Self.seal(Data(count: CreatorCatalog.maxEncodedBytes),
                                     attributes: [CatalogEnvelope.officialAttribute(subject: Self.owner)],
                                     mimeType: CatalogEnvelope.mimeType)
        let overhead = envelope.count - CreatorCatalog.maxEncodedBytes
        #expect((3_000...4_096).contains(overhead), "\(overhead) bytes")
        #expect(envelope.count <= CatalogEnvelope.maxBytes)
    }

    /// The table at `maxEncodedBytes`: a metadata TDF sealed here, the entry that carries it, and how many fit without a
    /// profile and with one of 525,388 bytes. A sealed size varies by some tens of bytes, since the manifest escapes each
    /// slash in the base64 of its random values.
    @Test(arguments: [(1, 3_828, 5_288, 790, 690), (3, 4_141, 5_706, 732, 640), (32, 8_726, 11_819, 353, 309)])
    func entriesThatFit(_ attributes: Int, _ metadata: Int, _ entry: Int, _ without: Int, _ with: Int) throws {
        let names = (0..<attributes).map { "https://patreon.example.com/attr/campaign/value/1234567\($0)" }
        let payload = try CatalogEntryMetadata(
            contentID: Self.owner, version: 1, payloadHash: String(repeating: "1", count: 64),
            title: String(repeating: "t", count: 40), publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            attributeFQNs: names).encoded()
        let sealed = try Self.seal(payload, attributes: names, mimeType: CatalogEntryMetadata.mimeType)
        #expect(abs(sealed.count - metadata) <= 64, "\(sealed.count) bytes")

        var catalog = CreatorCatalog(owner: Self.owner)
        let empty = catalog.encodedSize
        catalog.upsert(CreatorCatalog.Entry(contentID: Self.owner, version: 1, payloadHash: String(repeating: "1", count: 64),
                                            payloadSize: 123_456_789, metadata: Data(count: metadata)))
        // With the comma that follows it.
        #expect(catalog.encodedSize - empty + 1 == entry)
        #expect((CreatorCatalog.maxEncodedBytes - empty + 1) / entry == without)
        #expect((CreatorCatalog.maxEncodedBytes - empty + 1 - 525_399) / entry == with)
    }
}

import Foundation
import ImageIO
import Testing
@testable import ArkavoCatalog

/// The shared vectors in `Vectors/catalog-vectors.json`: each document, index, metadata payload and pointer must decode
/// exactly when it is marked valid, a profile must be shown exactly as far as its vector expects, and what is written again
/// must hold everything the vector says. The node runs the index and pointer vectors against its own parser, so the two agree.
struct CatalogVectorTests {
    struct Vector: Decodable, CustomTestStringConvertible {
        let kind: String
        let name: String
        let valid: Bool
        let text: String?
        let base64: String?
        /// On an `index` vector: the lowercase hex SHA-256 of its canonical form, which a `/2` pointer signs.
        let indexHash: String?
        /// On a valid `document` vector with a key beyond the required three: what a reader does with it.
        let expect: Expectation?

        var bytes: Data { text.map { Data($0.utf8) } ?? Data(base64Encoded: base64 ?? "") ?? Data() }
        var testDescription: String { "\(kind): \(name)" }
    }

    /// What becomes of a profile, or of one of its fields, in a reader that writes the document again.
    enum State: String, Decodable {
        /// Not in the document.
        case absent
        case shown
        /// Not shown, and written again unchanged.
        case kept
        /// Neither shown nor written again.
        case dropped
    }

    struct Expectation: Decodable {
        let profile: State
        let description: State
        let photo: State
        let banner: State
        /// The document as it is written again.
        let written: String
    }

    struct File: Decodable {
        let vectors: [Vector]
        let uuidShapedContentIDs: PolicyIDVectors
    }

    /// The `uuidShapedContentIDs` section: which strings are UUID-shaped, and how the node answers an entry listing a
    /// contentID at a version for a recording whose manifest uuid is `policyUUID`.
    struct PolicyIDVectors: Decodable {
        struct Shape: Decodable, CustomTestStringConvertible {
            let name: String
            let text: String
            let uuidShaped: Bool
            var testDescription: String { name }
        }

        struct Publish: Decodable, CustomTestStringConvertible {
            let name: String
            let contentID: String
            let version: UInt64
            let policyUUID: String
            /// Nil when accepted; `version` or `policyID` for the node's two 422s.
            let refusal: String?
            var testDescription: String { name }
        }

        let shapes: [Shape]
        let publish: [Publish]
    }

    static let file: File? = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Vectors/catalog-vectors.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(File.self, from: data)
    }()

    static let vectors: [Vector] = file?.vectors ?? []
    static let policyIDShapes = file?.uuidShapedContentIDs.shapes ?? []
    static let policyIDPublishes = file?.uuidShapedContentIDs.publish ?? []

    @Test func thePolicyIDVectorsLoad() {
        #expect(Self.policyIDShapes.contains { $0.uuidShaped } && Self.policyIDShapes.contains { !$0.uuidShaped })
        #expect(Set(Self.policyIDPublishes.map(\.refusal)) == [nil, "version", "policyID"])
    }

    @Test(arguments: policyIDShapes)
    func aContentIDIsUUIDShapedExactlyWhenTheVectorSays(_ shape: PolicyIDVectors.Shape) {
        #expect(CatalogField.isUUIDShaped(shape.text) == shape.uuidShaped)
    }

    /// Each case through what a publish reads: the recording's manifest, whose Policy ID `CatalogTDFManifest` lowercases,
    /// then the entry rule.
    @Test(arguments: policyIDPublishes)
    func anEntryIsRefusedExactlyAsTheNodeRefusesIt(_ vector: PolicyIDVectors.Publish) throws {
        let policy = try JSONSerialization.data(withJSONObject: ["uuid": vector.policyUUID, "body": [String: Any]()])
        let manifest = try JSONSerialization.data(withJSONObject: [
            "encryptionInformation": ["policy": policy.base64EncodedString(), "keyAccess": [Any]()] as [String: Any],
        ])
        let recordingPolicyID = try #require(CatalogTDFManifest(manifestJSON: manifest)?.policyID)
        let refusal: String?
        do {
            try CatalogPublicationCheck.check(contentID: vector.contentID, version: vector.version,
                                              recordingPolicyID: recordingPolicyID, index: 0)
            refusal = nil
        } catch .policyIDVersion(0) {
            refusal = "version"
        } catch .contentIDNotPolicyID(0) {
            refusal = "policyID"
        } catch {
            refusal = "\(error)"
        }
        #expect(refusal == vector.refusal)
    }

    @Test func theVectorsLoad() {
        #expect(Self.vectors.count > 100)
        for kind in ["document", "index", "metadata", "pointer"] {
            #expect(Self.vectors.contains { $0.kind == kind && $0.valid })
            #expect(Self.vectors.contains { $0.kind == kind && !$0.valid })
        }
        // Both pointer schemas: `/2`, and `/1` as the node still serves it.
        let pointers = Self.vectors.filter { $0.kind == "pointer" && $0.valid }.compactMap {
            try? CatalogPointer.decode($0.bytes)
        }
        #expect(pointers.contains { $0.indexHash != nil })
        #expect(pointers.contains { $0.indexHash == nil })
        // The node's three `index_hash_vectors`.
        #expect(Self.vectors.filter { $0.indexHash != nil }.map(\.name)
            == ["indexHash: empty", "indexHash: two, given out of order", "indexHash: byte order"])
    }

    /// Every valid document with a key beyond the required three says what a reader does with it, and no other vector does.
    @Test func everyVectorOfAnExtendedDocumentSaysWhatAReaderDoes() {
        for vector in Self.vectors {
            let isExtended = vector.kind == "document" && vector.valid && StrictJSON.parse(vector.bytes)?.object?.count != 3
            #expect((vector.expect != nil) == isExtended, "\(vector.name)")
        }
        let expected = Self.vectors.compactMap(\.expect)
        #expect(Set(expected.map(\.profile)) == [.absent, .shown, .kept, .dropped])
        #expect(Set(expected.map(\.description)) == [.absent, .shown, .kept, .dropped])
        #expect(Set(expected.map(\.photo)) == [.absent, .shown, .kept, .dropped])
        #expect(Set(expected.map(\.banner)) == [.absent, .shown, .kept, .dropped])
    }

    @Test(arguments: vectors.filter { $0.expect != nil })
    func aReaderShowsAndKeepsExactlyWhatTheVectorSays(_ vector: Vector) throws {
        let expect = try #require(vector.expect)
        let value = StrictJSON.parse(vector.bytes)?.object?["profile"]
        let catalog = try CreatorCatalog.decode(vector.bytes)
        let document = try catalog.encoded()
        #expect(String(decoding: document, as: UTF8.self) == expect.written)
        let written = StrictJSON.parse(document)?.object?["profile"]
        let profile = catalog.profile.value
        /// From what the document has, what an app may show, and what is written again.
        func state(_ key: StrictJSON.Key, isShown: Bool) -> State {
            guard let member = value?.object?[key] else { return .absent }
            guard let again = written?.object?[key] else {
                #expect(!isShown)
                return .dropped
            }
            #expect(again == member)
            return isShown ? .shown : .kept
        }
        let description = state("description", isShown: profile?.description != nil)
        let photo = state("photo", isShown: profile?.photo.image != nil)
        let banner = state("banner", isShown: profile?.banner.image != nil)
        #expect(description == expect.description)
        #expect(photo == expect.photo)
        #expect(banner == expect.banner)
        switch catalog.profile {
        case .profile: #expect(expect.profile == .shown)
        case .unsupported:
            #expect(expect.profile == .kept)
            #expect(written == value)
        case .absent:
            #expect(expect.profile == (value == nil ? .absent : .dropped))
            #expect(written == nil)
        }
        // What is shown is what the document says.
        if let text = profile?.description { #expect(value?.object?["description"] == .string(text)) }
        for (key, image) in [("photo", profile?.photo.image), ("banner", profile?.banner.image)] as [(StrictJSON.Key, EmbeddedImage?)] {
            guard let image else { continue }
            #expect(value?.object?[key]?.object?["data"] == .string(Base64URL.encode(image.data)))
            #expect(CGImageSourceCreateWithData(image.data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }?.width
                == image.width)
        }
    }

    /// Why each field that is not shown is not: the issues of the document vectors that have any.
    @Test func theDocumentVectorsHaveTheseIssues() {
        var issues: [String: [CreatorCatalogIssue]] = [:]
        for vector in Self.vectors where vector.kind == "document" {
            guard let catalog = try? CreatorCatalog.decode(vector.bytes), !catalog.issues.isEmpty else { continue }
            issues[vector.name] = catalog.issues
        }
        let photos: [String: EmbeddedImageError] = [
            "of 513 by 513 pixels": .dimensions, "not square": .notSquare, "without data": .shape, "not an object": .shape,
            "cut short": .malformedJPEG, "of 101 scans": .tooManyScans, "with a second picture after the first": .malformedJPEG,
            "with Exif": .metadata, "with a comment": .metadata, "with a color profile": .metadata,
            "with a JFIF thumbnail": .metadata, "with a byte after its JFIF header": .metadata, "with a JFXX thumbnail": .metadata,
            "with two JFIF headers": .metadata, "with a byte after its Adobe header": .metadata,
            "with a Huffman table no scan uses": .metadata, "with bytes after a Huffman table": .malformedJPEG,
            "with a fill byte": .metadata, "with a byte after its end": .metadata,
            "without the third component's scan": .malformedJPEG, "without a Huffman table its scan uses": .malformedJPEG,
            "with a quantization table changed after a scan used it": .malformedJPEG,
            "with a quantization table repeated after a scan used it": .metadata,
            "with a quantization table no component uses": .metadata, "with a restart interval no scan uses": .metadata,
            "of 4 components": .unsupportedFrame, "with two Adobe headers that disagree": .malformedJPEG,
        ]
        let descriptions: [String: ProfileDescriptionError] = [
            "of 1,001 bytes": .tooLong, "with a bidirectional override": .controlCharacter,
            "with a carriage return": .controlCharacter, "of invisible characters": .blank,
            "of a braille blank and a private-use character": .blank, "of a noncharacter": .blank, "not text": .notText,
        ]
        var expected: [String: [CreatorCatalogIssue]] = [
            "profile not an object": [.profileNotAnObject],
            "profile with unknown keys and an unknown image type": [.profile(.photo(.unsupportedType))],
            "profile with fields that are left out": [
                .profile(.description(.blank)), .profile(.photo(.metadata)), .profile(.banner(.encoding)),
            ],
            "profile with one field that is left out": [.profile(.photo(.metadata))],
            "profile with an unknown image type and more unknown keys in it": [.profile(.banner(.unsupportedType))],
            "profile photo, arithmetic-coded": [.profile(.photo(.unsupportedFrame))],
            "profile banner of 1,501 by 8 pixels": [.profile(.banner(.dimensions))],
            "profile photo, progressive, with a scan sent twice": [.profile(.photo(.malformedJPEG))],
            "profile critical names an unknown key": [.profile(.unsupportedCritical(1))],
            "profile critical names an absent key": [.profile(.critical)],
            "profile critical names itself": [.profile(.critical)],
            "profile critical names a key twice": [.profile(.critical)],
            "profile critical holds a number": [.profile(.critical)],
            "profile critical not an array": [.profile(.critical)],
        ]
        for (name, error) in photos { expected["profile photo \(name)"] = [.profile(.photo(error))] }
        for (name, error) in descriptions { expected["profile description \(name)"] = [.profile(.description(error))] }
        #expect(issues == expected)
    }

    /// A pointer or an index entry is a JSON object. The same values as an array, in the schema's key order, are refused,
    /// which a reader that deserializes a struct from a sequence would accept.
    @Test func arrayFormsAreRefused() throws {
        let names = ["pointer": ["/1 pointer as an array", "/2 pointer as an array"], "index": ["index entry as an array"]]
        for (kind, names) in names {
            for name in names {
                let vector = try #require(Self.vectors.first { $0.kind == kind && $0.name == name }, "\(kind): \(name)")
                #expect(!vector.valid)
                #expect(vector.text?.hasPrefix("[") == true)
            }
        }
        let pointers = Self.vectors.filter { $0.kind == "pointer" && $0.name.hasSuffix("as an array") }
        #expect(pointers.count == 2)
        for vector in pointers {
            #expect(throws: CatalogBundleError.pointer) { try CatalogPointer.decode(vector.bytes) }
        }
        let index = try #require(Self.vectors.first { $0.kind == "index" && $0.name == "index entry as an array" })
        #expect(throws: CreatorCatalogError.entryKeys(0)) { try CreatorCatalog.decodeIndex(index.bytes) }
    }

    /// An index vector's `indexHash` is the SHA-256 of its canonical form, as the node computes it from the parsed
    /// entries, and as `canonicalIndexHash()` computes it for the catalog listing them.
    @Test(arguments: vectors.filter { $0.indexHash != nil })
    func indexHashIsTheCanonicalIndexsSHA256(_ vector: Vector) throws {
        #expect(vector.kind == "index")
        #expect(vector.valid)
        let entries = try CreatorCatalog.decodeIndex(vector.bytes)
        #expect(CreatorCatalog.indexHash(entries) == vector.indexHash)
        let catalog = CreatorCatalog(owner: CreatorCatalogTests.owner, entries: entries.map {
            CreatorCatalog.Entry(contentID: $0.contentID, version: $0.version, payloadHash: $0.payloadHash,
                                 payloadSize: $0.payloadSize, metadata: CreatorCatalogTests.metadata)
        })
        #expect(try catalog.canonicalIndexHash() == vector.indexHash)
    }

    @Test(arguments: vectors)
    func vectorDecodesExactlyWhenValid(_ vector: Vector) {
        let accepted = switch vector.kind {
        case "document": (try? CreatorCatalog.decode(vector.bytes)) != nil
        case "index": (try? CreatorCatalog.decodeIndex(vector.bytes)) != nil
        case "metadata": (try? CatalogEntryMetadata.decode(vector.bytes)) != nil
        case "pointer": (try? CatalogPointer.decode(vector.bytes)) != nil
        default: !vector.valid
        }
        #expect(accepted == vector.valid)
    }

    /// What the encoders write decodes to the same value, so a valid vector survives a decode and re-encode.
    @Test(arguments: vectors.filter { $0.valid && ($0.kind == "document" || $0.kind == "metadata") })
    func validVectorRoundTrips(_ vector: Vector) throws {
        if vector.kind == "document" {
            let catalog = try CreatorCatalog.decode(vector.bytes)
            let again = try CreatorCatalog.decode(catalog.encoded())
            #expect(again == catalog)
            // What was left out is not written, so only what is kept without being shown is still an issue.
            #expect(again.issues == catalog.issues.filter { if case .profile(let issue) = $0 { issue.isKept } else { false } })
        } else {
            let metadata = try CatalogEntryMetadata.decode(vector.bytes)
            #expect(try CatalogEntryMetadata.decode(metadata.encoded()) == metadata)
        }
    }
}

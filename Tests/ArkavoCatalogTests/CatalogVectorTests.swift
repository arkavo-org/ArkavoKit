import Foundation
import Testing
@testable import ArkavoCatalog

/// The shared vectors in `Vectors/catalog-vectors.json`: each document, index, metadata payload and pointer must decode
/// exactly when it is marked valid. The node runs the index and pointer vectors against its own parser, so the two agree.
struct CatalogVectorTests {
    struct Vector: Decodable, CustomTestStringConvertible {
        let kind: String
        let name: String
        let valid: Bool
        let text: String?
        let base64: String?
        /// On an `index` vector: the lowercase hex SHA-256 of its canonical form, which a `/2` pointer signs.
        let indexHash: String?

        var bytes: Data { text.map { Data($0.utf8) } ?? Data(base64Encoded: base64 ?? "") ?? Data() }
        var testDescription: String { "\(kind): \(name)" }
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

    /// The issues of the document vectors that have any. A vector says only whether a reader accepts the document.
    @Test func theDocumentVectorsHaveTheseIssues() {
        var issues: [String: [CreatorCatalogIssue]] = [:]
        for vector in Self.vectors where vector.kind == "document" {
            guard let catalog = try? CreatorCatalog.decode(vector.bytes), !catalog.issues.isEmpty else { continue }
            issues[vector.name] = catalog.issues
        }
        #expect(issues == [
            "profile not an object": [.profileNotAnObject],
            "profile with unknown keys and an unknown image type": [.profile(.photo(.unsupportedType))],
            "profile with fields that are left out": [
                .profile(.description(.blank)), .profile(.photo(.metadata)), .profile(.banner(.encoding)),
            ],
            "profile description with a bidirectional override": [.profile(.description(.controlCharacter))],
            "profile description of invisible characters": [.profile(.description(.blank))],
            "profile photo of 101 scans": [.profile(.photo(.tooManyScans))],
            "profile photo with a color profile": [.profile(.photo(.metadata))],
            "profile photo with a JFIF thumbnail": [.profile(.photo(.metadata))],
            "profile photo with a byte after its JFIF header": [.profile(.photo(.metadata))],
            "profile photo with a JFXX thumbnail": [.profile(.photo(.metadata))],
            "profile critical names an unknown key": [.profile(.unsupportedCritical(1))],
            "profile critical names an absent key": [.profile(.critical)],
            "profile critical names itself": [.profile(.critical)],
            "profile critical names a key twice": [.profile(.critical)],
            "profile critical holds a number": [.profile(.critical)],
            "profile critical not an array": [.profile(.critical)],
        ])
        let profile = Self.vectors.first { $0.name == "profile" }.flatMap {
            try? CreatorCatalog.decode($0.bytes).profile.value
        }
        #expect(profile?.photo.image?.width == 16)
        #expect(profile?.banner.image?.height == 500)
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

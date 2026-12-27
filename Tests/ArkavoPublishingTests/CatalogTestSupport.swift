import ArkavoCatalog
import CryptoKit
import Foundation
import OpenTDFKit
import Synchronization
import XCTest
@testable import ArkavoPublishing

// Support for the tests of the `arkavo.creator-catalog/2` cycle: a KAS with a generated ML-KEM-1024 key and an RSA-2048
// key, a sealer that records what it seals and opens, a recording's manifest, and a stateful stand-in for the publishing
// node's catalog, node, session and blob routes. Nothing here touches the network.

/// Services and storage keys as an app would pass them in.
enum TestServices {
    static let node = URL(string: "https://node.example")!
    static let identity = URL(string: "https://identity.arkavo.net")!
    static let publishEntitlement = "https://example.com/attr/creator/value/publish"
    static let untitled = "Untitled recording"
}

enum TestKeys {
    static let seq = "Test.CatalogSeq"
    static let confirmed = "Test.CatalogConfirmed"
    static let everyone = "Test.CatalogEveryoneAudience"
    static let published = "Test.PublishedContent"
    static let links = "Test.PublishedContentLinks"
    static let archives = "Test.PublishedArchives"
}

extension TrustedKAS {
    static let test = TrustedKAS(host: "platform.arkavo.net")
}

// MARK: - KAS and sealer

/// A KAS holding one ML-KEM-1024 key, which it answers as its public key with the kid `m1`, and one RSA-2048 key pair,
/// for the whole test run. The RSA key opens catalog TDFs whose DEK is RSA-OAEP `wrapped`
/// (`legacyRSASeal`). Its rewrap unwraps the first key access object's DEK with the key its type names. It records
/// nothing: `TestCatalogSealer` records the calls a test asserts on.
struct CatalogTestKAS: CatalogKASClient {
    /// The kid the KAS answers with its ML-KEM-1024 key.
    static let kid = "m1"

    /// The ML-KEM-1024 public key as an SPKI PEM, as a KAS publishes it, and the private key's integrity-checked
    /// representation (`MLKEM1024.PrivateKey` isn't `Sendable`).
    private static let mlkem: (publicPEM: String, privateKey: Data) = {
        let key = try! MLKEM1024.PrivateKey()
        return (TDFCrypto.mlkem1024PublicKeyPEM(key.publicKey), key.integrityCheckedRepresentation)
    }()

    private static let rsa: (publicPEM: String, privatePEM: String) = {
        try! makeRSAKeyPair(bits: 2048)
    }()

    /// The ML-KEM-1024 public key's SPKI PEM.
    static var publicKeyPEM: String { mlkem.publicPEM }

    func publicKey(for _: URL) async throws -> CatalogKASPublicKey {
        CatalogKASPublicKey(pem: Self.publicKeyPEM, kid: Self.kid)
    }

    func rewrap(_ manifest: TDFManifest, at _: URL, token _: String) async throws -> SymmetricKey {
        guard let keyAccess = manifest.encryptionInformation.keyAccess.first else { throw KASRewrapError.emptyResponse }
        return try Self.unwrap(keyAccess)
    }

    /// Every manifest permitted: its first key access object's DEK, unwrapped with the private key.
    func rewrapAll(_ manifests: [TDFManifest], token: String) async throws -> [BulkRewrapOutcome] {
        var outcomes: [BulkRewrapOutcome] = []
        for manifest in manifests {
            outcomes.append(.permitted(try await rewrap(manifest, at: URL(string: CatalogFixtures.kasURL)!, token: token)))
        }
        return outcomes
    }

    /// The DEK `keyAccess` wraps: `mlkem-wrapped` with the ML-KEM-1024 key, RSA-OAEP `wrapped` with the RSA key.
    static func unwrap(_ keyAccess: TDFKeyAccessObject) throws -> SymmetricKey {
        switch keyAccess.type {
        case .mlkemWrapped:
            guard let wrappedKey = Data(base64Encoded: keyAccess.wrappedKey) else { throw TDFCryptoError.invalidWrappedKey }
            let privateKey = try MLKEM1024.PrivateKey(integrityCheckedRepresentation: mlkem.privateKey)
            return try TDFCrypto.unwrapSymmetricKeyWithMLKEM1024(privateKey: privateKey, wrappedKey: wrappedKey)
        case .wrapped:
            return try TDFCrypto.unwrapSymmetricKeyWithRSA(privateKeyPEM: rsa.privatePEM, wrappedKey: keyAccess.wrappedKey)
        default:
            throw TDFKASError.unsupportedKeyAccessType(keyAccess.type.rawValue)
        }
    }

    /// Opens `ztdf` with the test key and no token check: what a test reads a sealed envelope or metadata with.
    static func plaintext(of ztdf: Data) async throws -> Data {
        try await CatalogTDFSealer(kas: CatalogTestKAS(), trusted: .test).open(ztdf, token: "test")
    }

    /// Seals `plaintext` with the test key without recording it: how a test builds the catalog a stub serves.
    static func seal(_ plaintext: Data, policy: CatalogTDFPolicy, mimeType: String) async throws -> Data {
        try await CatalogTDFSealer(kas: CatalogTestKAS(), trusted: .test).seal(plaintext, policy: policy, mimeType: mimeType)
    }

    /// `plaintext` sealed as a catalog TDF with an RSA key: the same policy, with the DEK RSA-OAEP `wrapped` to
    /// the RSA key (kid `r1`).
    static func legacyRSASeal(_ plaintext: Data, policy: CatalogTDFPolicy, mimeType: String) throws -> Data {
        let kasURL = try XCTUnwrap(URL(string: policy.kasURL))
        let configuration = TDFEncryptionConfiguration(
            kas: TDFKasInfo(url: kasURL, publicKeyPEM: rsa.publicPEM, kid: "r1", keyType: .rsa),
            policy: try CatalogTDFSealer.policy(body: policy.body, uuid: UUID()), mimeType: mimeType)
        return try TDFEncryptor().encrypt(plaintext: plaintext, configuration: configuration).container.serializedData()
    }

    /// An RSA public key of `bits` as an SPKI PEM, as a KAS publishes it, and its private key as a PKCS#1 PEM.
    static func makeRSAKeyPair(bits: Int) throws -> (publicPEM: String, privatePEM: String) {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: bits]
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let publicPKCS1 = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              let privatePKCS1 = SecKeyCopyExternalRepresentation(privateKey, &error) as Data?
        else {
            throw error?.takeRetainedValue() ?? CocoaError(.featureUnsupported)
        }
        // SPKI: SEQUENCE { AlgorithmIdentifier rsaEncryption NULL, BIT STRING { RSAPublicKey } }.
        let rsaEncryption = Data([0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
        let spki = der(0x30, rsaEncryption + der(0x03, Data([0x00]) + publicPKCS1))
        return (pem("PUBLIC KEY", spki), pem("RSA PRIVATE KEY", privatePKCS1))
    }

    /// A DER element: `tag`, the length of `content`, then `content`.
    static func der(_ tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 {
            length.append(UInt8(content.count))
        } else {
            let bytes = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Data($0) }.drop { $0 == 0 }
            length.append(0x80 | UInt8(bytes.count))
            length.append(contentsOf: bytes)
        }
        return Data([tag]) + length + content
    }

    /// `der` as one PEM block labelled `label`.
    static func pem(_ label: String, _ der: Data) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }
}

/// `CatalogTDFSealing` as the service sees it: the real `CatalogTDFSealer` over `CatalogTestKAS`, so every seal is a
/// real ZTDF that `CatalogPublicationCheck` can read. It records each seal and open, and a test can make `open` fail.
final class TestCatalogSealer: CatalogTDFSealing, @unchecked Sendable {
    struct Seal: Sendable {
        let plaintext: Data
        let policy: CatalogTDFPolicy
        let mimeType: String
        let ztdf: Data
    }

    struct Open: Sendable {
        let ztdf: Data
        let token: String
    }

    /// One `openAll`: the TDFs it was given, in order, and the token.
    struct BulkOpen: Sendable {
        let ztdfs: [Data]
        let token: String
    }

    private let lock = NSLock()
    private let inner = CatalogTDFSealer(kas: CatalogTestKAS(), trusted: .test)
    private var recordedSeals: [Seal] = []
    private var recordedOpens: [Open] = []
    private var recordedBulkOpens: [BulkOpen] = []
    private var failure: (any Error)?
    private var bulkFailure: (any Error)?
    private var sealFailure: (any Error)?
    private var denied: Set<Data> = []
    private var failures: [Data: any Error] = [:]

    var seals: [Seal] { lock.withLock { recordedSeals } }
    var opens: [Open] { lock.withLock { recordedOpens } }
    /// Every `openAll`, in order.
    var bulkOpens: [BulkOpen] { lock.withLock { recordedBulkOpens } }
    /// The seals of envelopes, in order.
    var envelopeSeals: [Seal] { seals.filter { $0.mimeType == CatalogEnvelope.mimeType } }
    /// The seals of entry metadata, in order.
    var metadataSeals: [Seal] { seals.filter { $0.mimeType == CatalogEntryMetadata.mimeType } }

    /// Every later `open` throws `error` (after it is recorded); nil opens again.
    func failOpens(with error: (any Error)?) { lock.withLock { failure = error } }

    /// Every later `open` of `ztdf` throws `error` (after it is recorded); any other opens.
    func failOpens(of ztdf: Data, with error: any Error) { lock.withLock { failures[ztdf] = error } }

    /// Every later `seal` throws `error`, before it seals anything; nil seals again.
    func failSeals(with error: (any Error)?) { lock.withLock { sealFailure = error } }

    /// Every later `openAll` throws `error` as a failure of the whole bulk call (after it is recorded); nil opens again.
    func failBulkOpens(with error: (any Error)?) { lock.withLock { bulkFailure = error } }

    /// The KAS denies `ztdf` in every later `openAll`: its slot is nil.
    func deny(_ ztdf: Data) { lock.withLock { _ = denied.insert(ztdf) } }

    /// The KAS permits `ztdf` again.
    func permit(_ ztdf: Data) { lock.withLock { _ = denied.remove(ztdf) } }

    func seal(_ plaintext: Data, policy: CatalogTDFPolicy, mimeType: String) async throws -> Data {
        if let failure = lock.withLock({ sealFailure }) { throw failure }
        let ztdf = try await inner.seal(plaintext, policy: policy, mimeType: mimeType)
        lock.withLock { recordedSeals.append(Seal(plaintext: plaintext, policy: policy, mimeType: mimeType, ztdf: ztdf)) }
        return ztdf
    }

    func open(_ ztdf: Data, token: String) async throws -> Data {
        let failure = lock.withLock { () -> (any Error)? in
            recordedOpens.append(Open(ztdf: ztdf, token: token))
            return self.failure ?? failures[ztdf]
        }
        if let failure { throw failure }
        return try await inner.open(ztdf, token: token)
    }

    func openAll(_ ztdfs: [Data], token: String) async throws -> [Data?] {
        let (failure, denied) = lock.withLock { () -> ((any Error)?, Set<Data>) in
            recordedBulkOpens.append(BulkOpen(ztdfs: ztdfs, token: token))
            return (bulkFailure, self.denied)
        }
        if let failure { throw failure }
        let opened = try await inner.openAll(ztdfs, token: token)
        return zip(ztdfs, opened).map { denied.contains($0) ? nil : $1 }
    }
}

// MARK: - Fixtures

enum CatalogFixtures {
    static let sub = TestTokens.sub
    static let campaignID = "1234567"
    static let campaignFQN = "https://patreon.arkavo.com/attr/campaign/value/1234567"
    static let tierFQN = "https://patreon.arkavo.com/attr/campaign-tier/value/1234567_supporter"
    static let kasURL = "https://platform.arkavo.net"
    static let hashA = String(repeating: "ab", count: 32)
    static let hashB = String(repeating: "cd", count: 32)
    static let hashC = String(repeating: "ef", count: 32)
    /// Payload hashes a device's published-content record holds: 64 `a` and 64 `b`.
    static let recordedHashA = String(repeating: "a", count: 64)
    static let recordedHashB = String(repeating: "b", count: 64)
    /// 2026-10-19T01:02:03Z.
    static let publishedAt = Date(timeIntervalSince1970: 1_792_371_723)
    /// The envelope's policy body for `campaignID`, as the service writes it.
    static let envelopeBody = envelopeBody(attribute: campaignFQN)
    /// The creator's own attribute for `sub`: what an account with no Patreon campaign protects and seals its catalog
    /// with.
    static let creatorFQN = CatalogEnvelope.creatorAttribute(subject: sub)
    /// The purchase attribute for `sub`: what an account with no Patreon campaign protects and seals its catalog with
    /// when the app asks for it (`usesPurchaseAttribute`).
    static let purchaseFQN = CatalogEnvelope.purchaseAttribute(subject: sub)

    /// The envelope's policy body for one attribute, as the service writes it.
    static func envelopeBody(attribute: String) -> Data {
        Data(#"{"dataAttributes":[{"attribute":"\#(attribute)"}],"dissem":[]}"#.utf8)
    }

    /// The `body` of the fixture recording's policy, exactly as its `manifest.json` carries it.
    static let recordingBody: Data = {
        let attribute = "https://patreon.arkavo.com/attr"
        let tiers = ["free", "supporter", "plus", "founder"]
        var attributes = [#"{"attribute":"\#(attribute)/campaign/value/1234567"}"#]
        attributes += tiers.map { #"{"attribute":"\#(attribute)/campaign-tier/value/1234567_\#($0)"}"# }
        return Data((#"{"dataAttributes":["# + attributes.joined(separator: ",") + #"],"dissem":[]}"#).utf8)
    }()

    /// `manifest.json` of a FairPlay key-envelope recording whose one key access object is `mlkem-wrapped`, with 1,638
    /// bytes for its `wrappedKey`, the length of an ML-KEM-1024 one.
    static let recordingManifest = envelopeManifest(keyAccessType: "mlkem-wrapped",
                                                    wrappedKey: Data(repeating: 9, count: 1638).base64EncodedString())

    /// The same recording with an RSA-OAEP `wrapped` key.
    static let rsaRecordingManifest = envelopeManifest(keyAccessType: "wrapped",
                                                       wrappedKey: Data(repeating: 9, count: 256).base64EncodedString())

    private static func envelopeManifest(keyAccessType: String, wrappedKey: String) -> Data {
        let policy = #"{"arkavo:classification":{"filter":"passed","flagged":[],"v":1},"#
            + #""arkavo:components":[{"id":"video","keyBinding":"\#(Data(repeating: 1, count: 32).base64EncodedString())","kind":"video"}],"#
            + #""arkavo:fpsProfile":"urn:arkavo:fairplay:key-envelope:1","body":\#(String(decoding: recordingBody, as: UTF8.self)),"#
            + #""uuid":"\#(policyID)"}"#
        return Data((#"{"encryptionInformation":{"keyAccess":[{"kid":"m1","protocol":"kas","type":"\#(keyAccessType)","#
            + #""url":"\#(kasURL)","wrappedKey":"\#(wrappedKey)"}],"method":{"algorithm":"AES-256-GCM","isStreamable":true,"iv":""},"#
            + #""policy":"\#(Data(policy.utf8).base64EncodedString())","type":"split"},"#
            + #""payload":{"isEncrypted":true,"mimeType":"application/json","protocol":"zip","type":"reference","url":"0.payload"},"#
            + #""schemaVersion":"4.3.0"}"#).utf8)
    }

    /// A minimal recording `manifest.json`: a policy with `uuid`, `arkavo:classification` and a body of `attributes` and
    /// `dissem`, and one key access object of `keyAccessType` per KAS URL.
    static func recordingManifest(attributes: [String], dissem: [String] = [], kasURLs: [String] = [kasURL],
                                  policyID: String = UUID().uuidString.lowercased(),
                                  keyAccessType: String = "mlkem-wrapped") -> Data {
        let body: [String: Any] = ["dataAttributes": attributes.map { ["attribute": $0] }, "dissem": dissem]
        let policy: [String: Any] = [
            "uuid": policyID, "body": body,
            "arkavo:classification": ["filter": "passed", "flagged": [String](), "v": 1],
        ]
        let policyJSON = try! JSONSerialization.data(withJSONObject: policy, options: [.sortedKeys, .withoutEscapingSlashes])
        let manifest: [String: Any] = [
            "encryptionInformation": [
                "type": "split",
                "keyAccess": kasURLs.map { ["type": keyAccessType, "url": $0, "protocol": "kas", "wrappedKey": "AAAA"] },
                "policy": policyJSON.base64EncodedString(),
            ],
            "payload": ["type": "reference", "url": "0.payload", "protocol": "zip", "mimeType": "application/json",
                        "isEncrypted": true],
            "schemaVersion": "4.3.0",
        ]
        return try! JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// The fixture recording's policy without what the packaging and the content check add: `uuid` and `body`.
    static let policyOfBodyAlone = Data(
        (#"{"body":"# + String(decoding: recordingBody, as: UTF8.self) + #","uuid":"\#(policyID)"}"#).utf8)

    /// A policy with a member of those the packaging adds, first as it writes them.
    static func packaged(_ policyJSON: Data) -> Data {
        Data(#"{"arkavo:components":[{"id":"video","kind":"video"}],"#.utf8) + policyJSON.dropFirst()
    }

    /// The fixture recording's manifest with another policy.
    static func unpackagedManifest(_ policyJSON: Data) -> Data {
        var manifest = try! JSONSerialization.jsonObject(with: recordingManifest) as! [String: Any]
        var information = manifest["encryptionInformation"] as! [String: Any]
        information["policy"] = policyJSON.base64EncodedString()
        manifest["encryptionInformation"] = information
        return try! JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// A recording manifest whose policy lacks the campaign's attribute: one protected before its tier was chosen.
    static let manifestWithoutCampaign = recordingManifest(attributes: [tierFQN])
    /// A recording manifest protected for the creator's own account: that one attribute and nothing of Patreon's.
    static let creatorManifest = recordingManifest(attributes: [creatorFQN])
    /// A recording manifest protected for the account's purchase attribute: that one attribute, and neither the
    /// creator's own nor anything of Patreon's.
    static let purchaseManifest = recordingManifest(attributes: [purchaseFQN])

    static func publication(_ contentID: String, hash: String = hashA, size: UInt64 = 10, title: String = "Studio session",
                            manifest: Data = recordingManifest, replacing: [String] = []) -> CatalogPublication {
        CatalogPublication(contentID: contentID, payloadHash: hash, payloadSize: size, title: title,
                           publishedAt: publishedAt, recordingManifest: manifest, replacing: replacing)
    }

    /// The Policy ID of `recordingManifest` and `rsaRecordingManifest`: the contentID a publish lists them under.
    static let policyID = "1c2d3e4f-0000-4000-8000-00000000000a"
    /// Another Policy ID, and a recording manifest that carries it (the campaign's attribute, one ML-KEM KAO).
    static let otherPolicyID = "0f0e0d0c-0b0a-4908-8706-050403020100"
    static let otherPolicyManifest = recordingManifest(attributes: [campaignFQN], policyID: otherPolicyID)

    /// The `body` of a recording manifest's policy, re-serialized: equal to it as whole JSON values.
    static func body(of manifest: Data) throws -> Data {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: manifest) as? [String: Any])
        let information = try XCTUnwrap(root["encryptionInformation"] as? [String: Any])
        let policyData = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(information["policy"] as? String)))
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: policyData) as? [String: Any])
        return try JSONSerialization.data(withJSONObject: XCTUnwrap(policy["body"]), options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// One entry with its metadata sealed under the policy body of `manifest` (the fixture recording's by default),
    /// unrecorded. The metadata names the entry unless `metadataContentID` or `metadataVersion` names another, which
    /// makes a payload that decodes but isn't bound to the entry. `legacyRSAMetadata` seals the metadata with
    /// an RSA-OAEP `wrapped` DEK (`CatalogTestKAS.legacyRSASeal`).
    static func entry(_ contentID: String, version: UInt64 = 1, hash: String = hashA, size: UInt64 = 10,
                      title: String = "Studio session", manifest: Data? = nil, attributeFQNs: [String] = [campaignFQN],
                      metadataContentID: String? = nil, metadataVersion: UInt64? = nil,
                      at published: Date = publishedAt,
                      legacyRSAMetadata: Bool = false) async throws -> ArkavoCatalog.CreatorCatalog.Entry {
        let metadata = try CatalogEntryMetadata(
            contentID: metadataContentID ?? contentID, version: metadataVersion ?? version, payloadHash: hash, title: title,
            publishedAt: published, attributeFQNs: attributeFQNs).encoded()
        let body = try manifest.map { try self.body(of: $0) } ?? recordingBody
        let policy = CatalogTDFPolicy(body: body, kasURL: kasURL)
        let sealed = if legacyRSAMetadata {
            try CatalogTestKAS.legacyRSASeal(metadata, policy: policy, mimeType: CatalogEntryMetadata.mimeType)
        } else {
            try await CatalogTestKAS.seal(metadata, policy: policy, mimeType: CatalogEntryMetadata.mimeType)
        }
        return ArkavoCatalog.CreatorCatalog.Entry(
            contentID: contentID, version: version, payloadHash: hash, payloadSize: size, metadata: sealed)
    }

    /// The envelope of a catalog listing `entries`, sealed under `attribute` (the campaign's by default), unrecorded.
    static func envelope(_ entries: [ArkavoCatalog.CreatorCatalog.Entry], owner: String = sub,
                         attribute: String = campaignFQN) async throws -> Data {
        try await envelope(document: ArkavoCatalog.CreatorCatalog(owner: owner, entries: entries).encoded(),
                           attribute: attribute)
    }

    /// The envelope of exactly these document bytes, which another app may have written.
    static func envelope(document: Data, attribute: String = campaignFQN, kasURL: String = kasURL) async throws -> Data {
        try await CatalogTestKAS.seal(
            document, policy: CatalogTDFPolicy(body: envelopeBody(attribute: attribute), kasURL: kasURL),
            mimeType: CatalogEnvelope.mimeType)
    }

    /// The one attribute a sealed envelope's policy carries, read from its manifest.
    static func attributes(of ztdf: Data) throws -> [String] {
        let body = try XCTUnwrap(policy(of: ztdf)["body"] as? [String: Any])
        return try XCTUnwrap(body["dataAttributes"] as? [[String: String]]).compactMap { $0["attribute"] }
    }

    /// The envelope of a catalog listing `contentIDs`, each at version 1 with `hash`.
    static func envelope(listing contentIDs: [String], hash: String = hashA, owner: String = sub) async throws -> Data {
        var entries: [ArkavoCatalog.CreatorCatalog.Entry] = []
        for contentID in contentIDs { entries.append(try await entry(contentID, hash: hash)) }
        return try await envelope(entries, owner: owner)
    }

    /// The catalog an envelope holds, opened with the test key.
    static func catalog(in envelope: Data, owner: String = sub) async throws -> ArkavoCatalog.CreatorCatalog {
        try ArkavoCatalog.CreatorCatalog.decode(try await CatalogTestKAS.plaintext(of: envelope), owner: owner)
    }

    /// The metadata payload of an entry, opened with the test key.
    static func metadata(of entry: ArkavoCatalog.CreatorCatalog.Entry) async throws -> CatalogEntryMetadata {
        try CatalogEntryMetadata.decode(try await CatalogTestKAS.plaintext(of: entry.metadata))
    }

    /// The decoded policy object of a ZTDF, from its `manifest.json`.
    static func policy(of ztdf: Data) throws -> [String: Any] {
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: CatalogTDF.manifestJSON(of: ztdf)) as? [String: Any])
        let information = try XCTUnwrap(manifest["encryptionInformation"] as? [String: Any])
        let encoded = try XCTUnwrap(information["policy"] as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: encoded))) as? [String: Any])
    }

    /// A passkey that signs every prompt with the golden credential, for tests that don't count prompts. Its user
    /// handle is empty, which passes for any account.
    static let signingPasskey: CatalogAssertionProvider = { challenge, _ in
        CatalogSigningFixtures.assertion(challenge: challenge, userID: nil)
    }

    /// A manifest store in a fresh temporary directory, removed by `testCase`'s teardown.
    static func manifestStore(for testCase: XCTestCase) -> CatalogManifestDirectory {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CatalogManifests-\(UUID().uuidString)", isDirectory: true)
        testCase.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return CatalogManifestDirectory(directory: directory)
    }
}

// MARK: - Stub node

/// A stateful stand-in for the node's catalog, node, session and blob routes. It hashes with SHA-256 where the node
/// uses BLAKE3; the service under test is given the same function, so only the hashing algorithm differs. The envelope
/// is ciphertext to it, as to the node: it checks the bundle and the pointer, and keeps the clear `index`.
actor CatalogStub {
    struct Request: Sendable {
        let method: String
        let path: String
        let url: String
        let headers: [String: String]
        let body: Data?
        let cachePolicy: URLRequest.CachePolicy
        let timeoutInterval: TimeInterval
        var line: String { "\(method) \(path)" }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static let nodeEndpoint = String(repeating: "c3", count: 32)
    static let issuedAt = Date(timeIntervalSince1970: 1_792_371_723)

    let sub: String
    private(set) var requests: [Request] = []
    private var documents: [String: Data] = [:]

    /// Run `BundleVerifier` on `PUT /v2` and answer 422 `invalid bundle: <reason>` when it fails.
    var verifiesBundles: Bool
    private(set) var v2Pointer: CatalogPointer?
    private var v2BundleJSON: Data?
    /// The `index` of the last PUT the stub took.
    private(set) var lastIndex: Data?
    private var v2Failures: (status: Int, error: String, remaining: Int)?
    private var race: (seq: UInt64, envelope: Data)?
    private var move: (seq: UInt64, envelope: Data)?
    /// When set, `GET /v2/catalogs/<sub>` answers this as it is, whatever bundle is stored.
    private var v2ReadOverride: (status: Int, body: Data)?
    /// The policy uuid of the recording stored under a payload hash, lowercased as the node reads it, for the node's
    /// Policy ID rule. The stub holds no blobs, so only the hashes named here are checked against their
    /// entry's contentID.
    private var recordingPolicyIDs: [String: String] = [:]
    private var losesNextV2PutResponse = false
    private var responseLost = false
    private var moveAtBlobRead: (seq: UInt64, envelope: Data)?
    /// What `GET /publish/recordings/<hash>` answers for a payload hash, in order; the last repeats. The next answer
    /// is the owner the node holds now, which `PUT /v2` checks every entry against.
    private var owners: [String: [String]] = [:]
    /// When set, `GET /publish/recordings/<hash>` answers this status and error whatever the hash.
    private var ownerReadOverride: (status: Int, error: String)?
    private var dropsOwnerReads = false
    /// The node's publishing decision denies a request that names no device: the session, the ownership read and the
    /// catalog `PUT` answer 403 `publishing not permitted` without an `X-Entity-Token`.
    private var requiresDeviceToken = false
    /// A publish session was opened: the push that follows it claims a recording nobody owns.
    private var sessionOpened = false
    /// The routes the node's publishing decision denies, and the JSON value of the `reason` it gives, if any.
    private var publishDenial: (routes: Set<PublishRoute>, reason: String?)?

    /// A request the node's publishing decision can deny.
    enum PublishRoute: Sendable { case session, ownershipRead, catalogPut }

    /// The node's publishing decision denies `routes` with 403 `{"error":"publishing not permitted","reason":<reason>}`.
    /// `reason` is the JSON text of the member's value (`"\"device\""`, `"7"`); nil leaves the member out.
    func denyPublishing(on routes: Set<PublishRoute>, reason: String?) { publishDenial = (routes, reason) }

    private func denial(of route: PublishRoute) -> (Int, Data)? {
        guard let publishDenial, publishDenial.routes.contains(route) else { return nil }
        let reason = publishDenial.reason.map { #","reason":\#($0)"# } ?? ""
        return (403, Data(#"{"error":"publishing not permitted"\#(reason)}"#.utf8))
    }

    // Publishing routes.
    var nodeResponse: (Int, Data) = (200, Data("""
        {"endpointId":"\(CatalogStub.nodeEndpoint)","relayUrl":"https://relay.example/","directAddresses":["203.0.113.5:11204"]}
        """.utf8))
    var sessionResponse: (Int, String) = (201, "")
    /// `GET /blobs/<hash>` answers, in order; the last repeats. nil = 404.
    var blobSizes: [Int64?] = []

    /// - Parameter verifiesBundles: false for an account other than the fixture attestation's subject.
    init(sub: String, verifiesBundles: Bool = true) {
        self.sub = sub
        self.verifiesBundles = verifiesBundles
    }

    nonisolated var transport: PublishingTransport {
        PublishingTransport { request in
            let (status, data) = await self.handle(request)
            if await self.takeLostResponse() { throw URLError(.networkConnectionLost) }
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    func setVerifiesBundles(_ verifies: Bool) { verifiesBundles = verifies }

    /// Tells the stub which policy uuid the manifest of the recording stored under `payloadHash` carries, in either
    /// case: the node compares it in lowercase.
    func setRecordingPolicyID(_ policyID: String, payloadHash: String) {
        recordingPolicyIDs[payloadHash] = policyID.lowercased()
    }

    /// The next `PUT /v2/catalogs/<sub>` the stub takes is saved, and its answer never arrives: the transport throws.
    func loseNextV2PutResponse() { losesNextV2PutResponse = true }

    private func takeLostResponse() -> Bool {
        defer { responseLost = false }
        return responseLost
    }

    /// The next `times` `PUT /v2/catalogs/<sub>` answer `status` before looking at the body.
    func failV2Puts(status: Int, error: String, times: Int) {
        v2Failures = (status, error, times)
    }

    /// Stores `envelope` as the catalog at `seq`, with a bundle the fixture passkey signed.
    func setPointer(seq: UInt64, envelope: Data) {
        let indexHash = try! ArkavoCatalog.CreatorCatalog(owner: sub).canonicalIndexHash()
        let pointer = try! CatalogPointer(owner: sub, seq: seq, catalogHash: Self.hash(envelope),
                                          catalogSize: envelope.count, indexHash: indexHash, issuedAt: Self.issuedAt)
        v2BundleJSON = CatalogSigningFixtures.bundle(pointer: pointer.bytes).encoded()
        v2Pointer = pointer
        documents[pointer.catalogHash] = envelope
    }

    /// The next `PUT /v2` loses a race: another device's pointer is installed first, then the node answers 409.
    func raceNextV2Put(seq: UInt64, envelope: Data) {
        race = (seq, envelope)
    }

    /// Another device saves `envelope` at `seq` just before the next `PUT /v2` arrives, after the commit's pointer read: the
    /// node's precondition check then sees the moved base.
    func moveBaseBeforeNextV2Put(seq: UInt64, envelope: Data) {
        move = (seq, envelope)
    }

    /// Another device saves `envelope` at `seq` just after the next `GET /blobs/<hash>` is answered: between a publish's
    /// prepare and its commit.
    func moveBaseAfterNextBlobRead(seq: UInt64, envelope: Data) {
        moveAtBlobRead = (seq, envelope)
    }

    /// `GET /v2/catalogs/<sub>` answers `status` with exactly `body`.
    func setV2Response(status: Int, body: Data) { v2ReadOverride = (status, body) }

    /// `GET /v2/catalogs/<sub>` serves the stored bundle again.
    func clearV2Response() { v2ReadOverride = nil }

    /// Serves `data` at `GET /catalog-documents/<hash>` without moving the pointer.
    func storeDocument(_ data: Data, hash: String) { documents[hash] = data }

    /// Tells the stub who owns the recording under `payloadHash`, as the node's `owner` strings (`you`,
    /// `another account`, `none`): each `GET /publish/recordings/<hash>` takes the next answer, and the last repeats.
    /// An answer may instead be a read that fails: `drop` for a request that never arrives, or a status (`503`).
    /// A hash never named here is nobody's until a publish session opens and the caller's after it; this stub doesn't
    /// check it at the `PUT`.
    func setOwners(_ answers: [String], payloadHash: String) { owners[payloadHash] = answers }

    /// `GET /publish/recordings/<hash>` answers `status` with `{"error": <error>}`: a node without the route (404), a
    /// refused token (401).
    func setOwnerRead(status: Int, error: String) { ownerReadOverride = (status, error) }

    /// Every `GET /publish/recordings/<hash>` fails in the transport, with no answer.
    func dropOwnerReads() { dropsOwnerReads = true }

    /// The publish session, the ownership read and the catalog `PUT` answer 403 `publishing not permitted` to a request
    /// with no `X-Entity-Token`, as the node does when its publishing decision needs a device.
    func requireDeviceToken() { requiresDeviceToken = true }

    /// Whether the node has publish sessions: without them the session route answers 404 and no owner is recorded.
    private var recordsOwners: Bool { sessionResponse.0 != 404 }

    /// The owner the node holds for `payloadHash` now; nil for a hash the test never named.
    private func currentOwner(of payloadHash: String) -> String? {
        recordsOwners ? owners[payloadHash]?.first : nil
    }

    func setNode(_ status: Int, _ body: String) { nodeResponse = (status, Data(body.utf8)) }
    func setSession(_ status: Int, error: String = "") { sessionResponse = (status, error) }
    func setBlobSizes(_ sizes: [Int64?]) { blobSizes = sizes }

    /// The envelope the stored pointer names.
    var currentEnvelope: Data? {
        v2Pointer.flatMap { documents[$0.catalogHash] }
    }

    /// The catalog the stored pointer names, opened with the test key; nil with no pointer.
    func currentCatalog() async throws -> ArkavoCatalog.CreatorCatalog? {
        guard let envelope = currentEnvelope else { return nil }
        return try await CatalogFixtures.catalog(in: envelope, owner: sub)
    }

    private func handle(_ request: URLRequest) async -> (Int, Data) {
        let url = request.url!
        let path = url.path
        let method = request.httpMethod ?? "GET"
        requests.append(Request(method: method, path: path, url: url.absoluteString,
                                headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody,
                                cachePolicy: request.cachePolicy, timeoutInterval: request.timeoutInterval))
        switch (method, path) {
        case ("GET", _) where path.hasPrefix("/catalog-documents/"):
            guard let data = documents[String(path.dropFirst("/catalog-documents/".count))] else {
                return error(404, "catalog not found")
            }
            return (200, data)
        case ("GET", "/v2/catalogs/\(sub)"):
            // Widen the window an unserialized cycle would interleave in.
            for _ in 0..<5 { await Task.yield() }
            if let v2ReadOverride { return v2ReadOverride }
            guard let v2BundleJSON else { return error(404, "catalog not found") }
            return (200, v2BundleJSON)
        case ("PUT", "/v2/catalogs/\(sub)"):
            if let denial = denial(of: .catalogPut) { return denial }
            if requiresDeviceToken, request.value(forHTTPHeaderField: "X-Entity-Token") == nil {
                return error(403, "publishing not permitted")
            }
            return putV2(request.httpBody ?? Data(), headers: request.allHTTPHeaderFields ?? [:])
        case ("GET", "/node"):
            return nodeResponse
        case ("POST", "/publish/sessions"):
            if let denial = denial(of: .session) { return denial }
            if requiresDeviceToken, request.value(forHTTPHeaderField: "X-Entity-Token") == nil {
                return error(403, "publishing not permitted")
            }
            guard sessionResponse.0 < 300 else { return error(sessionResponse.0, sessionResponse.1) }
            sessionOpened = true
            return (sessionResponse.0, Data("{}".utf8))
        case ("GET", _) where path.hasPrefix("/publish/recordings/"):
            if dropsOwnerReads {
                responseLost = true
                return error(502, "storage unavailable")
            }
            if let denial = denial(of: .ownershipRead) { return denial }
            if requiresDeviceToken, request.value(forHTTPHeaderField: "X-Entity-Token") == nil {
                return error(403, "publishing not permitted")
            }
            if let ownerReadOverride { return error(ownerReadOverride.status, ownerReadOverride.error) }
            let hash = String(path.dropFirst("/publish/recordings/".count))
            let owner: String
            if !recordsOwners {
                owner = "none"
            } else if var answers = owners[hash], !answers.isEmpty {
                owner = answers.removeFirst()
                if !answers.isEmpty { owners[hash] = answers }  // the last answer repeats
                // An answer that is no owner: a request that never arrives, or a status.
                if owner == "drop" {
                    responseLost = true
                    return error(502, "storage unavailable")
                }
                if let status = Int(owner) {
                    return error(status, status == 503 ? "decision service unavailable" : "storage unavailable")
                }
            } else {
                owner = sessionOpened ? "you" : "none"
            }
            return (200, Data(#"{"hash":"\#(hash)","owner":"\#(owner)"}"#.utf8))
        case ("GET", _) where path.hasPrefix("/blobs/"):
            defer {
                if let move = moveAtBlobRead {
                    moveAtBlobRead = nil
                    setPointer(seq: move.seq, envelope: move.envelope)
                }
            }
            let hash = String(path.dropFirst("/blobs/".count))
            let size = blobSizes.isEmpty ? nil : blobSizes.removeFirst()
            if blobSizes.isEmpty, let size { blobSizes = [size] }  // the last answer repeats
            guard let size else { return error(404, "blob not found") }
            return (200, Data(#"{"hash":"\#(hash)","size":\#(size)}"#.utf8))
        default:
            return error(404, "no route")
        }
    }

    /// The seq of the pointer `GET /v2/catalogs/<sub>` serves, the node's `ETag` for it: an override's when one is set,
    /// else the stored one's.
    private func servedSeq() -> UInt64? {
        guard let v2ReadOverride else { return v2Pointer?.seq }
        guard v2ReadOverride.status == 200, let bundle = try? CatalogBundle.decode(v2ReadOverride.body) else { return nil }
        return (try? CatalogPointer.decode(bundle.pointer))?.seq
    }

    /// The node's `PUT /v2/catalogs/<sub>`, from the body check to the seq check.
    private func putV2(_ body: Data, headers: [String: String]) -> (Int, Data) {
        if let move {
            self.move = nil
            setPointer(seq: move.seq, envelope: move.envelope)
        }
        if let failure = v2Failures, failure.remaining > 0 {
            v2Failures = (failure.status, failure.error, failure.remaining - 1)
            return error(failure.status, failure.error)
        }
        if let race {
            self.race = nil
            setPointer(seq: race.seq, envelope: race.envelope)
            return error(409, "seq must be greater than the stored seq: another publish won")
        }
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              Set(root.keys) == ["bundle", "document", "index"],
              let bundleObject = root["bundle"] as? [String: Any],
              let bundleData = try? JSONSerialization.data(withJSONObject: bundleObject),
              let bundle = try? CatalogBundle.decode(bundleData),
              let documentText = root["document"] as? String,
              let index = root["index"] as? [[String: Any]],
              let indexData = try? JSONSerialization.data(withJSONObject: index) else {
            return error(400, "invalid request: the body must hold exactly bundle, document and index")
        }
        guard let envelope = Base64URL.decode(documentText), (1...CatalogEnvelope.maxBytes).contains(envelope.count) else {
            return error(422, "invalid request: document must be 1-4194304 bytes of unpadded base64url")
        }
        let pointer: CatalogPointer
        if verifiesBundles {
            do { pointer = try BundleVerifier.verify(bundle, owner: sub, document: envelope, hash: Self.hash) }
            catch let rejection as BundleVerifier.Rejection { return error(422, "invalid bundle: \(rejection.reason)") }
            catch let other { return error(422, "invalid bundle: \(other)") }
        } else {
            guard let parsed = try? CatalogPointer.decode(bundle.pointer), parsed.owner == sub,
                  parsed.catalogHash == Self.hash(envelope), parsed.catalogSize == envelope.count else {
                return error(422, "invalid bundle: pointer")
            }
            pointer = parsed
        }
        // The base the envelope was merged from: `If-Match` compared strongly, else `If-None-Match`; no header, no check.
        let etag = servedSeq().map { "\"\($0)\"" }
        if let ifMatch = headers["If-Match"] {
            let tags = ifMatch.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let etag, tags.contains(where: { $0 == "*" || $0 == etag }) else {
                return error(412, "catalog changed since it was read")
            }
        } else if let ifNoneMatch = headers["If-None-Match"], let etag {
            let tags = ifNoneMatch.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if tags.contains(where: { $0 == "*" || $0 == etag || $0 == "W/\(etag)" }) {
                return error(412, "catalog changed since it was read")
            }
        }
        // The node's owner rule, for every entry: no recording is another account's, then none is without an
        // owner. Each refusal names every entry it refuses, sorted. A node without publish sessions checks neither.
        for (owner, refusal) in [("another account", (403, "recording belongs to another account")),
                                 ("none", (422, "recording has no owner: push it again"))] {
            let refused = index.filter { ($0["payloadHash"] as? String).flatMap(currentOwner(of:)) == owner }
                .compactMap { $0["contentID"] as? String }.sorted()
            if !refused.isEmpty {
                let body: [String: Any] = ["error": refusal.1, "contentIDs": refused]
                return (refusal.0, try! JSONSerialization.data(withJSONObject: body))
            }
        }
        // The node's rule for a UUID-shaped contentID, for every entry in index order: it is the recording's
        // policy uuid in lowercase, so an uppercase contentID is refused, at version 1.
        for entry in index {
            guard let contentID = entry["contentID"] as? String, CatalogContentID.isUUIDShaped(contentID) else { continue }
            if let payloadHash = entry["payloadHash"] as? String, let policyID = recordingPolicyIDs[payloadHash],
               policyID != contentID {
                return error(422, "entry \(contentID) is not its recording's policy ID")
            }
            guard (entry["version"] as? NSNumber)?.uint64Value == 1 else {
                return error(422, "entry \(contentID): a policy ID's version is 1")
            }
        }
        if let stored = v2Pointer, pointer.seq <= stored.seq {
            return error(409, "seq must be greater than \(stored.seq)")
        }
        documents[pointer.catalogHash] = envelope
        v2Pointer = pointer
        v2BundleJSON = bundle.encoded()
        lastIndex = indexData
        if losesNextV2PutResponse {
            losesNextV2PutResponse = false
            responseLost = true
        }
        return (200, Data(#"{"owner":"\#(sub)","seq":\#(pointer.seq),"hash":"\#(pointer.catalogHash)","size":\#(envelope.count)}"#.utf8))
    }

    private func error(_ status: Int, _ message: String) -> (Int, Data) {
        (status, Data(#"{"error":"\#(message)"}"#.utf8))
    }
}

extension CatalogStub.Request {
    /// The parts of a `PUT /v2` body: the envelope, the bundle and the clear index.
    struct PutBody {
        let keys: [String]
        let envelope: Data
        let bundle: CatalogBundle
        let pointer: CatalogPointer
        /// `contentID`s of the clear index, in order, and each index entry's keys.
        let indexContentIDs: [String]
        let indexKeys: [[String]]
    }

    func putBody() throws -> PutBody {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
        let envelope = try XCTUnwrap(Base64URL.decode(XCTUnwrap(root["document"] as? String)))
        let bundleObject = try XCTUnwrap(root["bundle"] as? [String: Any])
        let bundle = try CatalogBundle.decode(JSONSerialization.data(withJSONObject: bundleObject))
        let index = try XCTUnwrap(root["index"] as? [[String: Any]])
        return PutBody(
            keys: root.keys.sorted(), envelope: envelope, bundle: bundle, pointer: try CatalogPointer.decode(bundle.pointer),
            indexContentIDs: index.compactMap { $0["contentID"] as? String }, indexKeys: index.map { $0.keys.sorted() })
    }

    /// The catalog a `PUT /v2` body's envelope holds, opened with the test key.
    func sentCatalog(owner: String = CatalogFixtures.sub) async throws -> ArkavoCatalog.CreatorCatalog {
        try await CatalogFixtures.catalog(in: try putBody().envelope, owner: owner)
    }
}

/// The token and `sub` a service's providers answer, which a test may change between a prepare and its commit.
final class Credentials: @unchecked Sendable {
    private let lock = NSLock()
    private var currentToken: String?
    private var currentSub: String?
    private var currentCampaign: String?

    init(token: String?, sub: String?, campaign: String? = CatalogFixtures.campaignID) {
        currentToken = token
        currentSub = sub
        currentCampaign = campaign
    }

    var token: String? {
        get { lock.withLock { currentToken } }
        set { lock.withLock { currentToken = newValue } }
    }

    /// The account. Setting it signs that account in: a token it holds is one of its own from then on.
    var sub: String? {
        get { lock.withLock { currentSub } }
        set {
            lock.withLock {
                currentSub = newValue
                if currentToken != nil, let newValue { currentToken = TestTokens.token(sub: newValue, exp: 4_000_000_000) }
            }
        }
    }

    /// Changes the account alone, as a sign-in between the two reads does.
    func tearSub(_ sub: String) { lock.withLock { currentSub = sub } }

    var campaign: String? {
        get { lock.withLock { currentCampaign } }
        set { lock.withLock { currentCampaign = newValue } }
    }
}

extension CatalogTagService {
    /// A service over test doubles: the stub node, the identity stub, `assertion` for the passkey sheet, `sealer` for the
    /// KAS, and stores in `defaults` and `manifests`, with `archives` as another source of manifests.
    /// - Parameter transport: What the requests to the node go out on, when it isn't the stub's own.
    static func test(stub: CatalogStub, transport: PublishingTransport? = nil, identity: IdentityStub = IdentityStub(),
                     assertion: @escaping CatalogAssertionProvider = CatalogFixtures.signingPasskey,
                     identityKeys: any IdentityKeyLookup = CatalogSigningFixtures.IdentityKeys(),
                     storage: any PublishingStorage, tokenProvider: @escaping @Sendable () -> String?,
                     subProvider: (@Sendable () -> String?)? = nil,
                     campaignProvider: @escaping @Sendable () -> String? = { CatalogFixtures.campaignID },
                     campaignStateProvider: (@Sendable (_ sub: String?) async -> PatreonCampaignState)? = nil,
                     usesPurchaseAttribute: Bool = false,
                     everyoneProvider: @escaping @Sendable (_ sub: String) async throws -> Bool = { _ in false },
                     mayCloseCatalog: @escaping @Sendable (_ sub: String) async throws -> Bool = { _ in false },
                     everyoneRefused: @escaping @Sendable (_ sub: String) async -> Void = { _ in },
                     everyoneAudience: Bool = false,
                     paidInEveryoneCatalog: Bool = false,
                     sealer: any CatalogTDFSealing = TestCatalogSealer(), manifests: any CatalogManifestStore,
                     archives: FakeArchives? = nil, scheme: ContentMarkingScheme = .shipped,
                     now: @escaping @Sendable () -> Date,
                     deviceToken: @escaping @Sendable (String) async -> String? = { _ in nil }) -> CatalogTagService {
        let store: any CatalogManifestStore = archives.map { ManifestsAndArchives(kept: manifests, archives: $0) } ?? manifests
        return CatalogTagService(
            baseURL: TestServices.node, transport: transport ?? stub.transport, tokenProvider: tokenProvider,
            subProvider: subProvider ?? { tokenProvider().flatMap(CWTSubject.sub(fromToken:)) },
            campaignState: campaignStateProvider ?? { _ in PatreonCampaignState(campaignID: campaignProvider()) },
            usesPurchaseAttribute: usesPurchaseAttribute,
            everyoneProvider: everyoneProvider, mayCloseCatalog: mayCloseCatalog, everyoneRefused: everyoneRefused,
            everyoneAudience: everyoneAudience, paidInEveryoneCatalog: paidInEveryoneCatalog,
            blake3: CatalogStub.hash,
            signer: CatalogSigner(identityURL: TestServices.identity, transport: identity.transport, assertion: assertion),
            identityKeys: identityKeys, seqs: CatalogSeqStore(storage: storage, key: TestKeys.seq, confirmedKey: TestKeys.confirmed), sealer: sealer,
            kasURL: CatalogFixtures.kasURL, manifests: store, scheme: scheme,
            now: now, deviceToken: deviceToken)
    }
}

extension CatalogManifestDirectory {
    /// Keeps the fixture recording's manifest under each of `CatalogFixtures`' hashes.
    func seeded() -> CatalogManifestDirectory {
        for hash in [CatalogFixtures.hashA, CatalogFixtures.hashB, CatalogFixtures.hashC] {
            try! store(CatalogFixtures.recordingManifest, for: hash)
        }
        return self
    }
}

// MARK: - Assertions over awaited values

/// `XCTUnwrap` for a value an `await` produced: XCTest's autoclosures can't hold an `await`.
func unwrapped<T>(_ value: T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws -> T {
    try XCTUnwrap(value, message, file: file, line: line)
}

/// `XCTAssertEqual` for values an `await` produced.
func assertEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String = "", file: StaticString = #filePath,
                               line: UInt = #line) {
    XCTAssertEqual(lhs, rhs, message, file: file, line: line)
}

/// `XCTAssertTrue` for a value an `await` produced.
func assertTrue(_ value: Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(value, message, file: file, line: line)
}

extension CatalogManifestDirectory {
    /// Keeps `json` as the manifest of an archive that was hashed.
    func store(_ json: Data, for payloadHash: String) throws {
        try store(RecordingManifest(json: json, proof: .hashedArchive), for: payloadHash)
    }
}

// MARK: - Other sources of manifests

/// Archives an app has beside the manifests it keeps: by contentID, each with the BLAKE3 its bytes hash to and its
/// `manifest.json`. It records which contentIDs were looked up, and in how many passes.
final class FakeArchives: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (hash: String, manifest: Data)]
    private var asked: [String] = []
    private var passCount = 0
    private var titles: [String: String] = [:]

    init(_ files: [String: (hash: String, manifest: Data)] = [:]) { self.files = files }

    /// The app's title of the recording `contentID` names.
    func setTitle(_ title: String, of contentID: String) { lock.withLock { titles[contentID] = title } }

    /// The contentIDs looked up, in order.
    var lookups: [String] { lock.withLock { asked } }
    /// How many times the archives were looked for: once per check that needs any.
    var passes: Int { lock.withLock { passCount } }

    func set(_ contentID: String, hash: String, manifest: Data) { lock.withLock { files[contentID] = (hash, manifest) } }
    func remove(_ contentID: String) { lock.withLock { files[contentID] = nil } }

    /// The manifests of the archives that are the payloads asked for.
    fileprivate func manifests(for entries: [CatalogManifestRequest]) -> [String: RecordingManifest] {
        lock.withLock {
            passCount += 1
            asked.append(contentsOf: entries.map(\.contentID))
            var found: [String: RecordingManifest] = [:]
            for entry in entries {
                guard let file = files[entry.contentID], file.hash == entry.payloadHash else { continue }
                found[entry.payloadHash] = RecordingManifest(json: file.manifest, proof: .hashedArchive)
            }
            return found
        }
    }

    /// The title of the archive with `entry`'s own bytes, or of the one with its Policy ID.
    fileprivate func title(of entry: CatalogManifestRequest, policyID: String?) -> String? {
        lock.withLock {
            let own = files[entry.contentID].flatMap { $0.hash == entry.payloadHash ? entry.contentID : nil }
            let named = policyID.flatMap { id in
                files.first { CatalogContentID.policyUUID(ofManifestJSON: $0.value.manifest) == id }?.key
            }
            return (own ?? named).flatMap { titles[$0] }
        }
    }
}

/// A store of kept manifests with `FakeArchives` as another source.
struct ManifestsAndArchives: CatalogManifestStore {
    let kept: any CatalogManifestStore
    let archives: FakeArchives

    func keptManifest(for payloadHash: String, size: UInt64) async -> RecordingManifest? {
        await kept.keptManifest(for: payloadHash, size: size)
    }

    func manifest(for payloadHash: String, size: UInt64) async throws -> RecordingManifest? {
        try await kept.manifest(for: payloadHash, size: size)
    }

    func manifests(for entries: [CatalogManifestRequest]) async throws -> [String: RecordingManifest] {
        archives.manifests(for: entries)
    }

    func store(_ manifest: RecordingManifest, for payloadHash: String) async throws {
        try await kept.store(manifest, for: payloadHash)
    }

    func title(of entry: CatalogManifestRequest, policyID: String?) async -> String? {
        archives.title(of: entry, policyID: policyID)
    }
}

// MARK: - Device token

/// Stands in for `DeviceTokenProvider.token(for:)`: records the passkey tokens it is asked for, in
/// order, and answers `token`. Nothing here touches App Attest.
final class DeviceTokenProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: String?
    private var asked: [String] = []
    private var hook: (@Sendable (String) async -> Void)?

    init(_ token: String? = "device-token-1") { answer = token }

    /// What the next call answers; nil gives no token.
    var token: String? {
        get { lock.withLock { answer } }
        set { lock.withLock { answer = newValue } }
    }

    /// The passkey tokens asked for, one per call.
    var calls: [String] { lock.withLock { asked } }

    /// Runs on each call, after it is recorded and before it answers.
    func onCall(_ hook: @escaping @Sendable (String) async -> Void) { lock.withLock { self.hook = hook } }

    /// The closure the publisher and the catalog service take.
    var provide: @Sendable (String) async -> String? {
        { [self] authToken in
            let hook = lock.withLock { () -> (@Sendable (String) async -> Void)? in
                asked.append(authToken)
                return self.hook
            }
            await hook?(authToken)
            return token
        }
    }
}

extension PublishingTransport.Answer {
    static func whole(_ data: Data, _ response: HTTPURLResponse) -> Self {
        Self(response: response, body: AsyncThrowingStream { parts in
            parts.yield(data)
            parts.finish()
        })
    }

    /// `status` and a body that `next` gives part by part, asked for as each is read, until nil. It ends after 64 MiB, more
    /// than any limit, so a reader without one gets something and its test fails.
    static func parts(_ status: Int = 200, to request: URLRequest, _ next: @escaping @Sendable () async -> Data?) -> Self {
        let given = Mutex(0)
        return Self(response: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                    body: AsyncThrowingStream {
            guard given.withLock({ $0 }) < 67_108_864, let part = await next() else { return nil }
            given.withLock { $0 += part.count }
            return part
        })
    }

    /// 200 with a body that has no end, as far as a limit goes.
    static func endless(to request: URLRequest) -> Self {
        parts(to: request) { Data(repeating: 0x20, count: 4_096) }
    }

    /// 200 with a body that never gets past its first byte. It ends after ten seconds, so a reader without a limit gets
    /// something and its test fails.
    static func stalled(to request: URLRequest) -> Self {
        let given = Mutex(false)
        return parts(to: request) {
            guard given.withLock({ given in
                defer { given = true }
                return given
            }) else { return Data("{".utf8) }
            try? await Task.sleep(for: .seconds(10))
            return nil
        }
    }
}

/// What a wait of a test throws when what it waits for doesn't end.
struct TookTooLong: Error {}

/// `work`'s value, or `TookTooLong` after ten seconds whatever `work` does: a test whose wait has no end fails.
func ending<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
    let first = FirstAnswer<Result<Value, any Error>>()
    let running = Task {
        do {
            first.give(.success(try await work()))
        } catch {
            first.give(.failure(error))
        }
    }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
        first.give(.failure(TookTooLong()))
    }
    defer {
        running.cancel()
        timer.cancel()
    }
    return try await withCheckedContinuation { first.install($0) }.get()
}

extension PublishingTransport {
    /// Any answer, however large or late.
    func callAsFunction(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await send(request, within: Limit(bytes: .max, seconds: 3_600))
    }
}

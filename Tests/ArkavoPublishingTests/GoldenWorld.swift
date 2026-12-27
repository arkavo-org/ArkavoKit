import ArkavoCatalog
import CryptoKit
import Foundation
import IrohSwift
import Synchronization
import ZIPFoundation

// What the recorded expected output in `Golden/*.json` was made with: the clock, ids, token, node, passkey and seals.
// `GoldenTests` runs the module with exactly this file and compares every request, body and result. Nothing here names
// a type of the module.

/// One thing that happened: a request with its headers and body, or a value a call gave.
struct GoldenRecord: Codable, Equatable {
    /// `PUT https://node.example/v2/catalogs/…`, or the name of a value.
    let line: String
    var headers: [String: String] = [:]
    /// The bytes as text when they are UTF-8.
    var text: String?
    /// The bytes as base64 when they aren't.
    var base64: String?

    init(_ line: String, headers: [String: String] = [:], bytes: Data? = nil) {
        self.line = line
        self.headers = headers
        guard let bytes else { return }
        if let text = String(data: bytes, encoding: .utf8) { self.text = text } else { base64 = bytes.base64EncodedString() }
    }

    init(_ line: String, headers: [String: String] = [:], _ text: String) {
        self.init(line, headers: headers, bytes: Data(text.utf8))
    }
}

/// The records of one case, in the order they happened.
final class Transcript: Sendable {
    private let kept = Mutex<[GoldenRecord]>([])

    var records: [GoldenRecord] { kept.withLock { $0 } }

    func add(_ record: GoldenRecord) { kept.withLock { $0.append(record) } }

    func add(_ request: URLRequest) {
        add(GoldenRecord("\(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "")",
                         headers: request.allHTTPHeaderFields ?? [:], bytes: request.httpBody))
    }
}

/// The recorded cases of one area, by name.
struct GoldenFile: Codable, Equatable {
    var cases: [String: [GoldenRecord]] = [:]

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }
}

typealias GoldenTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

enum GoldenWorld {
    static let sub = "0a1b2c3d-0000-4000-8000-000000000001"
    static let campaignID = "1234567"
    /// 2026-10-19T01:02:03Z.
    static let now = Date(timeIntervalSince1970: 1_792_371_723)
    static let kasURL = "https://platform.arkavo.net"
    static let nodeURL = URL(string: "https://node.example")!
    static let identityURL = URL(string: "https://identity.example")!
    static let deviceToken = "device-token"
    static let credentialID = Data(0..<16)
    static let untitled = "Untitled recording"

    /// An unsigned CWT with `sub` and an `exp` an hour from `now`, and nothing else.
    static let sessionToken = token(exp: UInt32(now.timeIntervalSince1970) + 3600)
    /// One that no clock calls expired, for a call that reads the real one.
    static let lastingToken = token(exp: 4_000_000_000)

    /// The identity service's device token of the account, number `number`: a claim beside the account's sets it apart.
    static func deviceToken(_ number: Int) -> String {
        token(claims: head(5, 2) + text("arkavo_account_id") + text(sub) + text("number") + text("\(number)"))
    }

    private static func token(exp: UInt32) -> String {
        token(claims: head(5, 2) + [0x02] + text(sub)
            + [0x04, 0x1A] + (0 ..< 4).reversed().map { UInt8(truncatingIfNeeded: exp >> ($0 * 8)) })
    }

    private static func head(_ major: UInt8, _ count: Int) -> [UInt8] {
        count < 24 ? [major << 5 | UInt8(count)] : [major << 5 | 24, UInt8(count)]
    }

    private static func text(_ value: String) -> [UInt8] { head(3, value.utf8.count) + Array(value.utf8) }

    private static func token(claims: [UInt8]) -> String {
        let message: [UInt8] = [0xD8, 0x3D, 0xD2, 0x84] + head(2, 1) + [0xA0] + [0xA0] + head(2, claims.count) + claims
            + head(2, 1) + [0x00]
        return Base64URL.encode(Data(message))
    }

    static func uuid(_ number: Int) -> UUID {
        UUID(uuidString: "00000000-0000-4000-8000-" + String(format: "%012x", number))!
    }

    static func campaignAttribute(_ id: String = campaignID) -> String {
        "https://patreon.arkavo.com/attr/campaign/value/\(id)"
    }

    static func answer(_ request: URLRequest, _ status: Int, _ body: Data) -> (Data, HTTPURLResponse) {
        (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

// MARK: - Archives

/// TDF archives with fixed bytes. The payload is the plaintext: the KAS and the cipher are outside what is compared.
enum GoldenTDF {
    static func manifest(policyJSON: Data, kasURL: String, mimeType: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "encryptionInformation": [
                "type": "split",
                "keyAccess": [["type": "mlkem-wrapped", "url": kasURL, "protocol": "kas", "wrappedKey": "AAAA", "kid": "m1"]],
                "policy": policyJSON.base64EncodedString(),
            ],
            "payload": ["type": "reference", "url": "0.payload", "protocol": "zip", "mimeType": mimeType,
                        "isEncrypted": true],
            "schemaVersion": "4.3.0",
        ], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func archive(manifest: Data, payload: Data) throws -> Data {
        let archive = try Archive(data: Data(), accessMode: .create)
        for (name, bytes) in [("0.payload", payload), ("0.manifest.json", manifest)] {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(bytes.count),
                                 modificationDate: Date(timeIntervalSince1970: 1_700_000_000), permissions: 0o644,
                                 compressionMethod: .none) { position, size in
                bytes.subdata(in: Int(position) ..< Int(position) + size)
            }
        }
        return archive.data ?? Data()
    }

    static func payload(of archive: Data) throws -> Data {
        let archive = try Archive(data: archive, accessMode: .read)
        guard let entry = archive["0.payload"] else { throw CocoaError(.fileReadCorruptFile) }
        var bytes = Data()
        _ = try archive.extract(entry) { bytes.append($0) }
        return bytes
    }
}

/// Seals with the ids 1, 2, 3…, and keeps each seal's policy, KAS and type in the transcript.
final class GoldenSeals: Sendable {
    private let count = Mutex(0)
    private let transcript: Transcript

    init(_ transcript: Transcript) { self.transcript = transcript }

    /// - Parameter policy: The policy bytes for a body and an id, as the sealer under test writes them.
    func seal(_ plaintext: Data, body: Data, kasURL: String, mimeType: String,
              policy: (_ body: Data, _ uuid: UUID) throws -> Data) throws -> Data {
        let number = count.withLock { $0 += 1; return $0 }
        let policyJSON = try policy(body, GoldenWorld.uuid(number))
        transcript.add(GoldenRecord("seal", headers: ["kas": kasURL, "mimeType": mimeType], bytes: policyJSON))
        transcript.add(GoldenRecord("sealed", bytes: plaintext))
        return try GoldenTDF.archive(
            manifest: GoldenTDF.manifest(policyJSON: policyJSON, kasURL: kasURL, mimeType: mimeType), payload: plaintext)
    }
}

// MARK: - The node, the identity service and the passkey

/// A publishing node and an identity service that keep one account's catalog, and write every request down.
actor GoldenNode {
    private let transcript: Transcript
    private var documents: [String: Data] = [:]
    private var bundle: Data?
    private var held: [String: Int] = [:]
    /// Answers for the next requests of a route, by `METHOD /path-prefix`, before the usual ones. `<last>` in a body is
    /// the path's last component.
    private var overrides: [(route: String, status: Int, body: String)] = []

    init(_ transcript: Transcript) { self.transcript = transcript }

    nonisolated var transport: GoldenTransport {
        { request in await self.handle(request) }
    }

    /// The stored catalog's pointer.
    var pointer: Data? { bundle.flatMap { try? CatalogBundle.decode($0) }?.pointer }

    func answerNext(_ route: String, _ status: Int, _ body: String) { overrides.append((route, status, body)) }

    /// The iroh push: the node has the file from here on.
    func ingest(_ file: Data) -> String {
        let hash = IrohBLAKE3.hex(file)
        held[hash] = file.count
        transcript.add(GoldenRecord("push", hash))
        return hash
    }

    /// Stores a catalog another app wrote.
    func store(envelope: Data, seq: UInt64) throws {
        let pointer = try CatalogPointer(
            owner: GoldenWorld.sub, seq: seq, catalogHash: IrohBLAKE3.hex(envelope), catalogSize: envelope.count,
            indexHash: CreatorCatalog(owner: GoldenWorld.sub).canonicalIndexHash(), issuedAt: GoldenWorld.now)
        documents[pointer.catalogHash] = envelope
        let signed = GoldenPasskey.assertion(challenge: Data(SHA256.hash(data: pointer.bytes)))
        bundle = try CatalogBundle(
            pointer: pointer.bytes, credentialID: signed.credentialID, authenticatorData: signed.authenticatorData,
            clientDataJSON: signed.clientDataJSON, signature: signed.signature, attestation: GoldenPasskey.attestation)
            .encoded()
    }

    private func handle(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        transcript.add(request)
        let path = request.url!.path
        let route = "\(request.httpMethod ?? "GET") \(path)"
        let last = request.url!.lastPathComponent
        if let index = overrides.firstIndex(where: { route.hasPrefix($0.route) }) {
            let next = overrides.remove(at: index)
            return GoldenWorld.answer(request, next.status, Data(next.body.replacing("<last>", with: last).utf8))
        }
        switch route {
        case "GET /node":
            let node = #"{"endpointId":"\#(GoldenPasskey.nodeID)","relayUrl":null,"directAddresses":["203.0.113.5:11204"]}"#
            return GoldenWorld.answer(request, 200, Data(node.utf8))
        case "POST /publish/sessions":
            return GoldenWorld.answer(request, 201, Data("{}".utf8))
        case "GET /publish/recordings/\(last)":
            let owner = held[last] == nil ? "none" : "you"
            return GoldenWorld.answer(request, 200, Data(#"{"hash":"\#(last)","owner":"\#(owner)"}"#.utf8))
        case "GET /blobs/\(last)":
            guard let size = held[last] else { return missing(request) }
            return GoldenWorld.answer(request, 200, Data(#"{"hash":"\#(last)","size":\#(size)}"#.utf8))
        case "GET /catalog-documents/\(last)":
            guard let document = documents[last] else { return missing(request) }
            return GoldenWorld.answer(request, 200, document)
        case "GET /v2/catalogs/\(GoldenWorld.sub)":
            guard let bundle else { return missing(request) }
            return GoldenWorld.answer(request, 200, bundle)
        case "PUT /v2/catalogs/\(GoldenWorld.sub)":
            return save(request)
        case "GET /authenticate":
            let id = Base64URL.encode(GoldenWorld.credentialID)
            let listing = #"{"publicKey":{"allowCredentials":[{"type":"public-key","id":"\#(id)"}]}}"#
            return GoldenWorld.answer(request, 200, Data(listing.utf8))
        case "POST /passkeys/credential-attestation":
            let attestation = Base64URL.encode(GoldenPasskey.attestation)
            return GoldenWorld.answer(request, 200, Data(#"{"attestation":"\#(attestation)"}"#.utf8))
        default:
            return missing(request)
        }
    }

    private func missing(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        GoldenWorld.answer(request, 404, Data(#"{"error":"not found"}"#.utf8))
    }

    private func save(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        guard let root = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any],
              let object = root["bundle"] as? [String: Any],
              let sent = try? CatalogBundle.decode(JSONSerialization.data(withJSONObject: object)),
              let pointer = try? CatalogPointer.decode(sent.pointer),
              let envelope = (root["document"] as? String).flatMap(Base64URL.decode),
              IrohBLAKE3.hex(envelope) == pointer.catalogHash else {
            return GoldenWorld.answer(request, 400, Data(#"{"error":"invalid request"}"#.utf8))
        }
        // The document and the pointer as they are, beside the request that has them encoded.
        transcript.add(GoldenRecord("pointer", bytes: sent.pointer))
        documents[pointer.catalogHash] = envelope
        bundle = sent.encoded()
        return GoldenWorld.answer(request, 200, Data("{}".utf8))
    }
}

/// An assertion of fixed bytes: what checks a signature is the node.
enum GoldenPasskey {
    static let nodeID = String(repeating: "c3", count: 32)
    static let localID = String(repeating: "a5", count: 32)
    static let attestation = Data((0 ..< 200).map { UInt8($0) })
    static let sessionSignature = Data(repeating: 0x5A, count: 64)

    struct Assertion {
        let credentialID: Data
        let authenticatorData: Data
        let clientDataJSON: Data
        let signature: Data
    }

    static func assertion(challenge: Data) -> Assertion {
        let client = #"{"type":"webauthn.get","challenge":"\#(Base64URL.encode(challenge))","origin":"https://identity.example"}"#
        return Assertion(credentialID: GoldenWorld.credentialID, authenticatorData: Data(repeating: 0x05, count: 37),
                         clientDataJSON: Data(client.utf8), signature: Data(repeating: 0x30, count: 70))
    }
}

// MARK: - Cases

/// A recording to publish, with a policy of its own.
struct GoldenRecording {
    let number: Int
    let fileName: String
    let title: String
    let fallbackTitle: String
    let attributes: [String]
    var nudity = false
    var violence = false
    /// The archive's payload; another one is another archive.
    var payload = "protected bytes"
    /// Another app's: its policy has the attributes and what the packaging adds, without what the content check writes.
    var isAnothers = false

    var uuid: UUID { GoldenWorld.uuid(0xA000 + number) }

    var plainPolicy: Data {
        let attributes = attributes.map { #"{"attribute":"\#($0)"}"# }.joined(separator: ",")
        return Data(#"{"arkavo:components":[{"id":"video","kind":"video"}],"body":{"dataAttributes":[\#(attributes)],"dissem":[]},"uuid":"\#(uuid.uuidString.lowercased())"}"#.utf8)
    }

    /// The archive on disk, with the policy the module under test wrote.
    func write(policyJSON: Data, to directory: URL) throws -> URL {
        let manifest = try GoldenTDF.manifest(policyJSON: policyJSON, kasURL: GoldenWorld.kasURL, mimeType: "video/mp4")
        let archive = try GoldenTDF.archive(manifest: manifest, payload: Data(payload.utf8))
        let url = directory.appendingPathComponent("\(number)-\(fileName)")
        try archive.write(to: url)
        return url
    }
}

enum GoldenStep {
    case publish(GoldenRecording)
    case remove(Int)
    case clear
    /// Another app saved this document, sealed under `attribute`.
    case store(document: String, attribute: String, seq: UInt64)
    /// The next request of the route gets this answer.
    case answerNext(String, Int, String)
    /// Whom the account's catalog is for from here on.
    case audience(GoldenAudience)
}

struct GoldenAudience: Equatable {
    var campaignID: String?
    var everyone = false
    var purchase = false
}

struct GoldenCase {
    let name: String
    let steps: [GoldenStep]

    static let campaign = GoldenAudience(campaignID: GoldenWorld.campaignID)
    static let tier = "https://patreon.arkavo.com/attr/campaign-tier/value/\(GoldenWorld.campaignID)_supporter"
    static let creatorAttribute = CatalogEnvelope.creatorAttribute(subject: GoldenWorld.sub)
    static let purchaseAttribute = CatalogEnvelope.purchaseAttribute(subject: GoldenWorld.sub)

    static func recording(_ number: Int, _ attributes: [String], title: String = "Studio session") -> GoldenRecording {
        GoldenRecording(number: number, fileName: "recording_\(number).mov", title: title,
                        fallbackTitle: "Recording \(number)", attributes: attributes)
    }

    static let category = "https://arkavo.net/attr/content-category/value/nudity"

    /// Recordings of another app, whose policies hold a content category as an attribute.
    static let markings: [GoldenCase] = {
        func anothers(_ number: Int, _ attributes: [String]) -> GoldenRecording {
            var recording = recording(number, attributes)
            recording.isAnothers = true
            return recording
        }
        return [
            GoldenCase(name: "a policy with a category beside its audience", steps: [
                .audience(campaign), .publish(anothers(12, [GoldenWorld.campaignAttribute(), category])), .remove(12),
            ]),
            GoldenCase(name: "a policy with a category alone", steps: [
                .audience(campaign), .publish(anothers(13, [category])),
            ]),
        ]
    }()

    /// - Parameter official: The account's official attribute, which the module under test names.
    static func all(official: String) -> [GoldenCase] {
        let campaignAttributes = [GoldenWorld.campaignAttribute(), tier]
        let first = recording(1, campaignAttributes)
        var flagged = recording(2, campaignAttributes, title: "  “Käse” / <b>\u{1F3AC}</b> \\ \"quoted\"\n")
        flagged.nudity = true
        flagged.violence = true
        var untitled = recording(3, campaignAttributes, title: "   ")
        untitled.violence = true
        // The same file, protected again: a new policy, so a new item in place of the first.
        let again = GoldenRecording(number: 4, fileName: first.fileName, title: first.title, fallbackTitle: "Recording 1",
                                    attributes: campaignAttributes, payload: "protected again")
        let purchase = GoldenAudience(purchase: true)
        let everyone = GoldenAudience(campaignID: GoldenWorld.campaignID, everyone: true)
        let paid = recording(5, [official, GoldenWorld.campaignAttribute()], title: "Paid")
        let free = recording(6, [official], title: "Free")
        let profile = #"""
        {"schema":"arkavo.creator-catalog/2","owner":"\#(GoldenWorld.sub)","entries":[],\#
        "profile":{"description":"About a studio","later":{"n":1}},"another":[true,null,"é"]}
        """#
        return [
            GoldenCase(name: "a campaign's catalog", steps: [
                .audience(campaign), .publish(first), .publish(flagged), .publish(untitled), .publish(first),
                .publish(again), .remove(2), .clear, .clear,
            ]),
            GoldenCase(name: "a creator's own catalog", steps: [
                .audience(GoldenAudience()), .publish(recording(7, [creatorAttribute])), .remove(7),
            ]),
            GoldenCase(name: "a purchase catalog", steps: [
                .audience(purchase), .publish(recording(8, [purchaseAttribute])), .publish(recording(7, [creatorAttribute])),
            ]),
            GoldenCase(name: "a catalog for everyone", steps: [
                .audience(everyone), .publish(free), .publish(paid), .remove(6),
            ]),
            GoldenCase(name: "opening a listed catalog to everyone", steps: [
                .audience(campaign), .publish(first), .audience(everyone), .publish(paid), .publish(free), .remove(1),
                .publish(paid),
            ]),
            GoldenCase(name: "another app's document is kept", steps: [
                .audience(campaign), .store(document: profile, attribute: GoldenWorld.campaignAttribute(), seq: 41),
                .publish(first), .remove(1),
            ]),
            GoldenCase(name: "a save that lost to another is made again", steps: [
                .audience(campaign), .publish(first),
                .answerNext("PUT /v2/catalogs/", 412, #"{"error":"catalog changed since it was read"}"#),
                .publish(recording(9, campaignAttributes)),
                .answerNext("PUT /v2/catalogs/", 409, #"{"error":"seq must be greater than 3"}"#),
                .remove(9),
            ]),
            GoldenCase(name: "refusals", steps: [
                .audience(campaign), .publish(recording(10, [tier])), .publish(recording(11, [creatorAttribute])),
                .answerNext("POST /publish/sessions", 403, #"{"error":"publishing not permitted","reason":"device"}"#),
                .publish(first),
                .answerNext("GET /publish/recordings/", 200, #"{"hash":"<last>","owner":"another account"}"#),
                .publish(first),
                .answerNext("GET /v2/catalogs/", 403, #"{"error":"not entitled to catalog"}"#),
                .publish(first),
            ]),
        ]
    }
}

// MARK: - Running a case

/// What a case is run with: everything a publisher takes, whichever module it comes from.
final class GoldenEnvironment: Sendable {
    let transcript = Transcript()
    let node: GoldenNode
    let seals: GoldenSeals
    let directory: URL
    private let current = Mutex(GoldenCase.campaign)

    init() throws {
        node = GoldenNode(transcript)
        seals = GoldenSeals(transcript)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("golden-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    var audience: GoldenAudience {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }
}

/// The module under test, reduced to what the cases ask of it.
struct GoldenModule {
    struct Publisher {
        let publish: (_ archive: URL, _ recording: GoldenRecording) async throws -> (contentID: String, replaced: [String])
        let remove: (_ contentID: String) async throws -> Void
        let clear: () async throws -> Bool
        /// The error's case, without what wraps it.
        let describe: (any Error) -> String
    }

    /// The account's official attribute.
    let official: String
    /// The policy of a recording that passed the content check.
    let policyJSON: (GoldenRecording) async throws -> Data
    /// The policy a small document is sealed under.
    let sealPolicy: @Sendable (_ body: Data, _ uuid: UUID) throws -> Data
    let publisher: (GoldenEnvironment) throws -> Publisher

    func run(_ golden: GoldenCase) async throws -> [GoldenRecord] {
        let environment = try GoldenEnvironment()
        defer { try? FileManager.default.removeItem(at: environment.directory) }
        let transcript = environment.transcript
        let publisher = try publisher(environment)
        for step in golden.steps {
            do {
                switch step {
                case .audience(let audience):
                    environment.audience = audience
                case .answerNext(let route, let status, let body):
                    await environment.node.answerNext(route, status, body)
                case .store(let document, let attribute, let seq):
                    let body = Data(#"{"dataAttributes":[{"attribute":"\#(attribute)"}],"dissem":[]}"#.utf8)
                    let envelope = try environment.seals.seal(
                        Data(document.utf8), body: body, kasURL: GoldenWorld.kasURL, mimeType: CatalogEnvelope.mimeType,
                        policy: sealPolicy)
                    try await environment.node.store(envelope: envelope, seq: seq)
                case .publish(let recording):
                    transcript.add(GoldenRecord("== publish \(recording.number)"))
                    let policyJSON = recording.isAnothers ? recording.plainPolicy : try await policyJSON(recording)
                    transcript.add(GoldenRecord("policy", bytes: policyJSON))
                    let archive = try recording.write(policyJSON: policyJSON, to: environment.directory)
                    let listed = try await publisher.publish(archive, recording)
                    transcript.add(GoldenRecord("listed", ([listed.contentID] + listed.replaced).joined(separator: " ")))
                case .remove(let number):
                    transcript.add(GoldenRecord("== remove \(number)"))
                    try await publisher.remove(GoldenWorld.uuid(0xA000 + number).uuidString.lowercased())
                case .clear:
                    transcript.add(GoldenRecord("== clear"))
                    transcript.add(GoldenRecord("cleared", "\(try await publisher.clear())"))
                }
            } catch {
                transcript.add(GoldenRecord("refused", publisher.describe(error)))
            }
        }
        return transcript.records
    }
}

// MARK: - Device tokens

/// An identity service and an App Attest that answer in turn, for one account and one device.
final class GoldenDevice: Sendable {
    struct State {
        var now = GoldenWorld.now
        var keys: [String: String] = [:]
        var made = 0
        var challenges = 0
        var overrides: [(route: String, status: Int, body: String)] = []
    }

    static let handle = "studio one"
    let transcript = Transcript()
    let state = Mutex(State())

    var now: Date { state.withLock { $0.now } }

    func answer(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        transcript.add(request)
        let route = "\(request.httpMethod ?? "GET") \(request.url!.path)"
        let (status, body) = state.withLock { state -> (Int, String) in
            if let index = state.overrides.firstIndex(where: { route.hasPrefix($0.route) }) {
                let next = state.overrides.remove(at: index)
                return (next.status, next.body)
            }
            switch route {
            case "POST /device-check/attest": return (200, "{}")
            case "POST /device-check/assert": return (200, #"{"token":"\#(GoldenWorld.deviceToken(state.challenges))"}"#)
            default:
                state.challenges += 1
                return (200, #"{"challenge":"challenge-\#(state.challenges)"}"#)
            }
        }
        return GoldenWorld.answer(request, status, Data(body.utf8))
    }

    func generateKey() -> String {
        state.withLock {
            $0.made += 1
            transcript.add(GoldenRecord("generateKey", "key/\($0.made)+="))
            return "key/\($0.made)+="
        }
    }

    func attest(_ keyID: String, _ clientDataHash: Data) -> Data {
        transcript.add(GoldenRecord("attestKey \(keyID)", bytes: clientDataHash))
        return Data("attestation of \(keyID)".utf8)
    }

    func assert(_ keyID: String, _ clientDataHash: Data) -> Data {
        transcript.add(GoldenRecord("generateAssertion \(keyID)", bytes: clientDataHash))
        return Data("assertion by \(keyID)".utf8)
    }

    /// The 15-second bound never passes, and a short wait is over at once.
    @Sendable static func wait(_ seconds: TimeInterval) async throws {
        if seconds > 5 { try await Task.sleep(for: .seconds(600)) }
    }

    /// - Parameter token: `token(for:)` of a provider over this device.
    func run(_ token: (_ authToken: String) async -> String?) async -> [GoldenRecord] {
        func ask(after seconds: TimeInterval, _ answers: [(String, Int, String)] = []) async {
            state.withLock {
                $0.now += seconds
                $0.overrides = answers.map { (route: $0.0, status: $0.1, body: $0.2) }
            }
            transcript.add(GoldenRecord("== after \(Int(seconds)) s"))
            transcript.add(GoldenRecord("token", await token(GoldenWorld.sessionToken) ?? "none"))
        }
        // The account isn't listed yet at first; then its key is bound and used.
        await ask(after: 0, [("GET /device-check/challenge/", 400, "User Not Found")])
        await ask(after: 0)
        await ask(after: 700)
        // The binding is lost: no other key within a day, then another one.
        await ask(after: 700, [("POST /device-check/assert", 400, "Device Not Found")])
        await ask(after: 86_400)
        await ask(after: 700, [("POST /device-check/assert", 400, "Device Not Found")])
        await ask(after: 86_400, [("POST /device-check/attest", 403, #"{"error":"key_policy_rejected","message":"no"}"#)])
        await ask(after: 86_400)
        return transcript.records
    }
}

// MARK: - Single values

/// The module's functions whose result goes into a file, a request or a link by itself.
protocol GoldenValues {
    static func policyJSON(attributes: [String], nudity: Bool, violence: Bool, foundNudity: Bool, foundViolence: Bool,
                           uuid: UUID) async throws -> Data
    /// The policy that names what a recording shows as content categories, from its creator's tags.
    static func categoryPolicyJSON(attributes: [String], nudity: Bool, violence: Bool, uuid: UUID) async throws -> Data
    static func recordingPolicy(manifestJSON: Data) throws -> (body: Data, kasURL: String, attributes: [String])
    /// `attributes` without what says only what a recording shows: what a new archive takes from an earlier one.
    static func audience(of attributes: [String]) -> [String]
    /// Whether a recording with this manifest names an audience at all.
    static func namesAnAudience(manifestJSON: Data) throws -> Bool
    static func policyUUID(ofManifestJSON: Data) -> String?
    static func assetID(forPolicyJSON: Data) throws -> String
    static func fileKey(forRecordingFileName: String) -> String
    static func replacementCandidates(publishing: String, fileName: String, recorded: Set<String>) -> [String]
    static func creatorLink(sub: String, handle: String?) -> URL
    static func contentLink(sub: String, contentID: String) -> URL
    /// `GetDecision` for the account's official attribute, with `lastingToken`.
    static func decisionRequest(_ transport: @escaping GoldenTransport) async
    /// The KAS public key.
    static func publicKeyRequest(_ transport: @escaping GoldenTransport) async
}

extension GoldenValues {
    /// Every combination of tags, for every kind of audience, and with an earlier archive's categories among them.
    static func categories(official: String) async throws -> [GoldenRecord] {
        let transcript = Transcript()
        let campaign = [GoldenWorld.campaignAttribute(), GoldenCase.tier]
        let none = "https://arkavo.net/attr/content-category/value/none"
        let audiences = [campaign, [GoldenCase.creatorAttribute], [official], [none] + campaign + [GoldenCase.category], [none], []]
        for (number, attributes) in audiences.enumerated() {
            transcript.add(GoldenRecord("attributes \(number)", attributes.joined(separator: " ")))
            for tags in 0 ..< 4 {
                let (nudity, violence) = (tags & 1 != 0, tags & 2 != 0)
                let line = "\(number), nudity \(nudity), violence \(violence)"
                do {
                    let policy = try await categoryPolicyJSON(attributes: attributes, nudity: nudity, violence: violence,
                                                              uuid: GoldenWorld.uuid(number * 4 + tags))
                    transcript.add(GoldenRecord("policy \(line)", bytes: policy))
                } catch {
                    transcript.add(GoldenRecord("no policy \(line)", "\(error)"))
                }
            }
        }
        return transcript.records
    }

    static func markings() async throws -> [GoldenRecord] {
        let transcript = Transcript()
        let category = GoldenCase.category
        let audience = [GoldenWorld.campaignAttribute(), GoldenCase.tier]
        let lists = [
            [], [category], audience, audience + [category], [category] + audience,
            [GoldenCase.creatorAttribute, category, "https://arkavo.net/attr/content-category/value/violence"],
            // Not of that namespace: attributes like any other.
            ["https://example.com/attr/content-category/value/nudity"], ["https://arkavo.net/attr/content-category"],
        ]
        for (number, attributes) in lists.enumerated() {
            transcript.add(GoldenRecord("attributes \(number)", attributes.joined(separator: " ")))
            let kept = Self.audience(of: attributes)
            transcript.add(GoldenRecord("audience \(number)", kept.joined(separator: " ")))
            let recording = GoldenCase.recording(number, attributes)
            let manifest = try GoldenTDF.manifest(policyJSON: recording.plainPolicy, kasURL: GoldenWorld.kasURL,
                                                  mimeType: "video/mp4")
            transcript.add(GoldenRecord("names an audience \(number)", "\(try namesAnAudience(manifestJSON: manifest))"))
            do {
                let policy = try await policyJSON(attributes: kept, nudity: true, violence: false, foundNudity: false,
                                                  foundViolence: false, uuid: recording.uuid)
                transcript.add(GoldenRecord("policy \(number)", bytes: policy))
            } catch {
                transcript.add(GoldenRecord("no policy \(number)", "\(error)"))
            }
        }
        return transcript.records
    }

    static func records() async throws -> [GoldenRecord] {
        let transcript = Transcript()
        let attributes = [GoldenWorld.campaignAttribute(), GoldenCase.tier]
        for bits in 0 ..< 16 {
            let policy = try await policyJSON(attributes: attributes, nudity: bits & 1 != 0, violence: bits & 2 != 0,
                                              foundNudity: bits & 4 != 0, foundViolence: bits & 8 != 0, uuid: GoldenWorld.uuid(bits))
            transcript.add(GoldenRecord("policy \(bits)", bytes: policy))
        }
        let policy = try await policyJSON(attributes: attributes, nudity: false, violence: true, foundNudity: false,
                                          foundViolence: false, uuid: GoldenWorld.uuid(16))
        transcript.add(GoldenRecord("assetID", try assetID(forPolicyJSON: policy)))
        // Another writer's policy: white space, escapes, a number JSONSerialization would write otherwise.
        let foreign = Data(#"""
        { "uuid" : "0F0E0D0C-0B0A-4908-8706-050403020100", "other": 1.50,
          "body": { "dissem" : [ ] , "dataAttributes":[ {"attribute":"https:\/\/example.com\/attr\/a\/value\/\u00e9", "n": 1.0} ] } }
        """#.utf8)
        for (name, json) in [("ours", policy), ("another writer's", foreign)] {
            let manifest = try GoldenTDF.manifest(policyJSON: json, kasURL: GoldenWorld.kasURL, mimeType: "video/mp4")
            let read = try recordingPolicy(manifestJSON: manifest)
            transcript.add(GoldenRecord("policy body, \(name)", headers: ["kas": read.kasURL], bytes: read.body))
            transcript.add(GoldenRecord("attributes, \(name)", read.attributes.joined(separator: " ")))
            transcript.add(GoldenRecord("policy ID, \(name)", policyUUID(ofManifestJSON: manifest) ?? "none"))
        }
        let id = GoldenWorld.uuid(16).uuidString.lowercased()
        for name in ["recording_1.mov", "recording_1.tdf", "Übung 2.mov", "0F0E0D0C-0B0A-4908-8706-050403020100.mov", ""] {
            transcript.add(GoldenRecord("file key of \(name)", fileKey(forRecordingFileName: name)))
            let candidates = replacementCandidates(publishing: id, fileName: name, recorded: ["b", "a", id])
            transcript.add(GoldenRecord("replacing for \(name)", candidates.joined(separator: " ")))
        }
        for handle in [nil, "Studio-One.arkavo.social", "not a handle"] {
            transcript.add(GoldenRecord("creator link", creatorLink(sub: GoldenWorld.sub, handle: handle).absoluteString))
        }
        transcript.add(GoldenRecord("content link", contentLink(sub: GoldenWorld.sub, contentID: "a b&c/é").absoluteString))
        let transport: GoldenTransport = { request in
            transcript.add(request)
            return GoldenWorld.answer(request, 503, Data())
        }
        await decisionRequest(transport)
        await publicKeyRequest(transport)
        return transcript.records
    }
}

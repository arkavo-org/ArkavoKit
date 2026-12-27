import ArkavoCatalog
import Foundation
import IrohSwift
import OpenTDFKit
import Testing
@testable import ArkavoPublishing

/// The module writes the recorded expected output, byte for byte: the policies, the entries' metadata, the catalog
/// documents, the policies they are sealed under, the pointers, the messages that are signed, and every request to the
/// node, the identity service, the platform and the KAS. `GoldenWorld` says what it is recorded with.
@Suite struct GoldenTests {
    @Test(arguments: GoldenCase.all(official: CatalogAudience.officialAttribute(subject: GoldenWorld.sub)!))
    func publishesAsRecorded(_ golden: GoldenCase) async throws {
        let expected = try #require(try Self.fixture("publishing").cases[golden.name])
        Self.compare(try await PublishingUnderTest.module.run(golden), with: expected)
    }

    /// Values that say what a recording shows: none is an audience, in a policy or for the catalog.
    @Test(arguments: GoldenCase.markings) func readsMarkingsAsRecorded(_ golden: GoldenCase) async throws {
        let expected = try #require(try Self.fixture("markings").cases[golden.name])
        Self.compare(try await PublishingUnderTest.module.run(golden), with: expected)
    }

    @Test func takesAnAudienceFromAnEarlierPolicyAsRecorded() async throws {
        let expected = try #require(try Self.fixture("markings").cases["values"])
        Self.compare(try await ValuesUnderTest.markings(), with: expected)
    }

    /// The creator's tags as content categories. What the analysis found, here the opposite of the tags, changes no byte.
    @Test func writesTheCreatorsTagsAsCategoriesAsRecorded() async throws {
        let official = try #require(CatalogAudience.officialAttribute(subject: GoldenWorld.sub))
        Self.compare(try await ValuesUnderTest.categories(official: official),
                     with: try #require(try Self.fixture("categories").cases["values"]))
    }

    @Test func everyRecordedCaseIsRun() throws {
        let official = try #require(CatalogAudience.officialAttribute(subject: GoldenWorld.sub))
        #expect(Set(try Self.fixture("publishing").cases.keys) == Set(GoldenCase.all(official: official).map(\.name)))
        #expect(Set(try Self.fixture("markings").cases.keys) == Set(GoldenCase.markings.map(\.name) + ["values"]))
    }

    @Test func writesTheValuesAsRecorded() async throws {
        Self.compare(try await ValuesUnderTest.records(), with: try #require(try Self.fixture("values").cases["values"]))
    }

    @Test func mintsDeviceTokensAsRecorded() async throws {
        let device = GoldenDevice()
        let provider = DeviceTokenProvider(
            identityURL: GoldenWorld.identityURL, transport: PublishingTransport { device.answer($0) }, attester: Attester(device: device),
            handle: { $0 == GoldenWorld.sub ? GoldenDevice.handle : nil },
            keys: DeviceKeyStore(get: { sub in device.state.withLock { $0.keys[sub] } },
                                 save: { key, sub in device.state.withLock { $0.keys[sub] = key } },
                                 delete: { sub in device.state.withLock { $0.keys[sub] = nil } }),
            storage: MemoryStorage(), storageKeyPrefix: "Golden",
            now: { device.now }, wait: GoldenDevice.wait)
        Self.compare(await device.run { await provider.token(for: $0) },
                     with: try #require(try Self.fixture("device").cases["device tokens"]))
    }

    private static func fixture(_ name: String) throws -> GoldenFile {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Golden/\(name).json")
        return try JSONDecoder().decode(GoldenFile.self, from: Data(contentsOf: url))
    }

    /// Record by record, so a difference names the request or the value it is in.
    private static func compare(_ actual: [GoldenRecord], with expected: [GoldenRecord],
                                sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(actual.map(\.line) == expected.map(\.line), sourceLocation: sourceLocation)
        for (actual, expected) in zip(actual, expected) {
            #expect(actual == expected, sourceLocation: sourceLocation)
        }
    }
}

extension GoldenCase: CustomTestStringConvertible {
    var testDescription: String { name }
}

// MARK: - The module under test

private struct Seals: CatalogTDFSealing {
    let seals: GoldenSeals

    func seal(_ plaintext: Data, policy: CatalogTDFPolicy, mimeType: String) async throws -> Data {
        try seals.seal(plaintext, body: policy.body, kasURL: policy.kasURL, mimeType: mimeType) {
            try CatalogTDFSealer.policy(body: $0, uuid: $1).json
        }
    }

    func open(_ ztdf: Data, token _: String) async throws -> Data { try GoldenTDF.payload(of: ztdf) }

    func openAll(_ ztdfs: [Data], token _: String) async throws -> [Data?] {
        try ztdfs.map { try GoldenTDF.payload(of: $0) }
    }
}

private struct LocalNode: PublishingNode {
    let environment: GoldenEnvironment

    func endpointID() async throws -> String { GoldenPasskey.localID }

    func sign(_ message: Data) async throws -> Data {
        environment.transcript.add(GoldenRecord("sign", bytes: message))
        return GoldenPasskey.sessionSignature
    }

    func push(fileURL: URL, to _: IrohNodeAddress) async throws -> String {
        await environment.node.ingest(try Data(contentsOf: fileURL))
    }
}

private struct Approved: UploadApproving {
    func approve(manifestJSON _: Data, authToken _: String) async throws {}
}

private struct Findings: SensitiveContentAnalyzing {
    let isAnalysisEnabled = true
    var nudity = false
    var violence = false

    func analyzeVideo(at _: URL, progress _: @escaping @Sendable (Double) -> Void) async throws -> SensitiveContentFindings {
        var detected: Set<SensitiveContentFindings.Detected> = []
        if nudity { detected.insert(.sexuallyExplicit) }
        if violence { detected.insert(.goreOrViolence) }
        return SensitiveContentFindings(isSensitive: !detected.isEmpty, detected: detected)
    }
}

private struct Attester: DeviceAttesting {
    let device: GoldenDevice
    let isSupported = true

    func generateKey() async throws -> String { device.generateKey() }
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data { device.attest(keyID, clientDataHash) }
    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data { device.assert(keyID, clientDataHash) }
}

/// The recorded bundles carry fixed bytes that no key signed, so each is one this device knows already.
private struct NoKeys: IdentityKeyLookup {
    func key(for _: Data) async throws -> IdentityKey? {
        Issue.record("a catalog this device knows was looked up")
        return nil
    }
}

private enum PublishingUnderTest {
    static var module: GoldenModule { GoldenModule(
        official: CatalogAudience.officialAttribute(subject: GoldenWorld.sub)!,
        policyJSON: { recording in
            try await ValuesUnderTest.policyJSON(
                attributes: recording.attributes, nudity: recording.nudity, violence: recording.violence,
                foundNudity: false, foundViolence: false, uuid: recording.uuid)
        },
        sealPolicy: { try CatalogTDFSealer.policy(body: $0, uuid: $1).json },
        publisher: { environment in
            let storage = MemoryStorage()
            return GoldenModule.Publisher(
                publish: { archive, recording in
                    let entry = try await publisher(environment, storage).publish(
                        archive: archive, recordingFileName: recording.fileName, title: recording.title,
                        fallbackTitle: recording.fallbackTitle, requiredStoredAudience: nil, requiredNewAudience: nil)
                    return (entry.contentID, entry.replaced)
                },
                remove: { try await publisher(environment, storage).remove(contentID: $0, for: GoldenWorld.sub) },
                clear: { try await publisher(environment, storage).clearCatalog(of: GoldenWorld.sub) },
                describe: { "\(($0 as? CatalogCommitFailure)?.error ?? $0)" })
        })
    }

    private static func seqs(_ storage: MemoryStorage) -> CatalogSeqStore {
        CatalogSeqStore(storage: storage, key: "Seq", confirmedKey: "Confirmed")
    }

    private static func publisher(_ environment: GoldenEnvironment, _ storage: MemoryStorage) async throws -> IrohPublisher {
        if let pointer = await environment.node.pointer {
            seqs(storage).confirm(ConfirmedCatalog(try CatalogPointer.decode(pointer), isEmpty: false), sub: GoldenWorld.sub)
        }
        let transport = PublishingTransport(environment.node.transport)
        let signer = CatalogSigner(identityURL: GoldenWorld.identityURL, transport: transport) { challenge, allowed in
            let ids = allowed.map { $0.base64EncodedString() }.joined(separator: ",")
            environment.transcript.add(GoldenRecord("prompt", headers: ["allowed": ids], bytes: challenge))
            let signed = GoldenPasskey.assertion(challenge: challenge)
            return CatalogAssertion(credentialID: signed.credentialID, authenticatorData: signed.authenticatorData,
                                    clientDataJSON: signed.clientDataJSON, signature: signed.signature, userID: nil)
        }
        let catalog = CatalogTagService(
            baseURL: GoldenWorld.nodeURL, transport: transport, tokenProvider: { GoldenWorld.sessionToken },
            subProvider: { GoldenWorld.sub },
            campaignState: { _ in PatreonCampaignState(campaignID: environment.audience.campaignID) },
            usesPurchaseAttribute: environment.audience.purchase,
            everyoneProvider: { _ in environment.audience.everyone }, everyoneAudience: true,
            paidInEveryoneCatalog: true, signer: signer, identityKeys: NoKeys(),
            seqs: Self.seqs(storage),
            sealer: Seals(seals: environment.seals), kasURL: "https://platform.arkavo.net",
            manifests: CatalogManifestDirectory(directory: environment.directory.appendingPathComponent("manifests")),
            scheme: .shipped, now: { GoldenWorld.now }, deviceToken: { _ in GoldenWorld.deviceToken })
        return IrohPublisher(
            serviceURL: GoldenWorld.nodeURL, expectedNodeID: GoldenPasskey.nodeID, transport: transport,
            tokenProvider: { GoldenWorld.sessionToken }, sessionToken: { .value(GoldenWorld.sessionToken) },
            catalog: catalog, node: { LocalNode(environment: environment) },
            published: PublishedContentStore(storage: storage, key: "Published", linksKey: "Links", archivesKey: "Archives"),
            publishEntitlement: "https://example.com/attr/creator/value/publish", untitled: GoldenWorld.untitled,
            deviceToken: { _ in GoldenWorld.deviceToken }, approval: Approved(), now: { GoldenWorld.now },
            sleep: { _ in })
    }
}

private enum ValuesUnderTest: GoldenValues {
    static func policyJSON(attributes: [String], nudity: Bool, violence: Bool, foundNudity: Bool, foundViolence: Bool,
                           uuid: UUID) async throws -> Data {
        let classification = try await SafetyFilter.classify(
            videoAt: GoldenMovies.plain, declaration: ContentDeclaration(nudity: nudity, violence: violence),
            analyzer: Findings(nudity: foundNudity, violence: foundViolence))
        return try TDFPolicyBuilder.policyJSON(attributeFQNs: attributes, classification: classification, uuid: uuid)
    }

    static func categoryPolicyJSON(attributes: [String], nudity: Bool, violence: Bool, uuid: UUID) async throws -> Data {
        let analysis = try await SafetyFilter.analyze(videoAt: GoldenMovies.plain,
                                                      analyzer: Findings(nudity: !nudity, violence: !violence))
        let tagging = SafetyFilter.finalize(analysis, tags: ContentDeclaration(nudity: nudity, violence: violence))
        return try TDFPolicyBuilder.policyJSON(attributeFQNs: attributes, tagging: tagging, uuid: uuid)
    }

    static func recordingPolicy(manifestJSON: Data) throws -> (body: Data, kasURL: String, attributes: [String]) {
        let policy = try RecordingPolicy(manifestJSON: manifestJSON, scheme: .shipped)
        return (policy.body, policy.kasURL, policy.attributeFQNs)
    }

    static func audience(of attributes: [String]) -> [String] { ContentMarkingScheme.shipped.audience(of: attributes) }

    static func namesAnAudience(manifestJSON: Data) throws -> Bool {
        try RecordingPolicy(manifestJSON: manifestJSON, scheme: .shipped).hasAudienceAttribute
    }

    static func policyUUID(ofManifestJSON json: Data) -> String? { CatalogContentID.policyUUID(ofManifestJSON: json) }

    static func assetID(forPolicyJSON json: Data) throws -> String { try CatalogContentID.assetID(forPolicyJSON: json) }

    static func fileKey(forRecordingFileName name: String) -> String { CatalogContentID.fileKey(forRecordingFileName: name) }

    static func replacementCandidates(publishing id: String, fileName: String, recorded: Set<String>) -> [String] {
        CatalogContentID.replacementCandidates(publishing: id, fileName: fileName, recordedForFile: recorded)
    }

    private static let links = CreatorLinks(baseURL: URL(string: "https://app.arkavo.com")!)

    static func creatorLink(sub: String, handle: String?) -> URL {
        links.creatorLink(sub: sub, handle: handle, includesHandle: true)
    }

    static func contentLink(sub: String, contentID: String) -> URL { links.contentLink(sub: sub, contentID: contentID) }

    static func decisionRequest(_ transport: @escaping GoldenTransport) async {
        let decision = EveryoneAudienceDecision(platformURL: URL(string: GoldenWorld.kasURL)!,
                                                transport: PublishingTransport(transport),
                                                token: { GoldenWorld.lastingToken })
        _ = await decision.answer(for: GoldenWorld.sub)
    }

    static func publicKeyRequest(_ transport: @escaping GoldenTransport) async {
        let client = OpenTDFCatalogKASClient(
            trusted: TrustedKAS(host: "platform.arkavo.net"), transport: PublishingTransport(transport),
            wellKnown: { throw CocoaError(.coderReadCorrupt) })
        _ = try? await client.publicKey(for: URL(string: GoldenWorld.kasURL)!)
    }
}

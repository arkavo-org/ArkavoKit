import ArkavoCatalog
import CryptoKit
import Foundation
import OpenTDFKit
import Synchronization
import XCTest
import ZIPFoundation
@testable import ArkavoPublishing

/// `CatalogTDF` offline: sealing the catalog's small JSON documents as ZTDF and opening them again. The KAS is `FakeKAS`,
/// which holds `CatalogTestKAS`'s keys and records every call. Nothing touches the network.
final class CatalogTDFTests: XCTestCase {
    private static let kasURL = "https://platform.arkavo.net"
    private static let token = "catalog-tdf-test-token"
    /// An envelope's policy body for campaign 1234567.
    private static let envelopeBody = Data(
        #"{"dataAttributes":[{"attribute":"https://patreon.arkavo.com/attr/campaign/value/1234567"}],"dissem":[]}"#.utf8)
    private static let envelopePolicy = CatalogTDFPolicy(body: envelopeBody, kasURL: kasURL)
    private static let document = Data(
        #"{"entries":[],"owner":"\#(TestTokens.owner)","schema":"arkavo.creator-catalog/2"}"#.utf8)

    func testSealWritesOnlyUuidAndBodyAndTheMimeType() async throws {
        let sealer = CatalogTDFSealer(kas: FakeKAS(), trusted: .test)
        let ztdf = try await sealer.seal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)

        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.policyJSON(of: ztdf)) as? [String: Any])
        XCTAssertEqual(policy.keys.sorted(), ["body", "uuid"])
        let manifest = try XCTUnwrap(CatalogTDFManifest(ztdf: ztdf), "ArkavoCatalog can't read the sealed archive")
        XCTAssertEqual(manifest.mimeType, CatalogEnvelope.mimeType)
        XCTAssertFalse(try XCTUnwrap(manifest.policyID).isEmpty)
        // The DEK is wrapped to the KAS's ML-KEM-1024 key, with its kid, under AES-256-GCM: never RSA-OAEP `wrapped`.
        let information = try TDFLoader().load(from: ztdf).manifest.encryptionInformation
        XCTAssertEqual(information.keyAccess.map(\.type), [.mlkemWrapped])
        XCTAssertEqual(information.keyAccess.map(\.kid), [CatalogTestKAS.kid])
        XCTAssertEqual(information.keyAccess.map { Data(base64Encoded: $0.wrappedKey)?.count }, [1638])
        XCTAssertEqual(information.method.algorithm, "AES-256-GCM")
    }

    func testOpenRefusesAnUntrustedKAS() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let sealed = try await sealer.seal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)
        var container = try TDFLoader().load(from: sealed)

        // The only key access object names another host.
        var elsewhere = container
        elsewhere.manifest.encryptionInformation.keyAccess[0].url = "https://kas.example.com"
        // The trusted KAS first, then another host: every URL must pass, not just the one rewrapped.
        var stray = container.manifest.encryptionInformation.keyAccess[0]
        stray.url = "https://kas.example.com"
        container.manifest.encryptionInformation.keyAccess.append(stray)

        let refused = try [elsewhere.serializedData(), container.serializedData()]
        for ztdf in refused {
            do {
                _ = try await sealer.open(ztdf, token: Self.token)
                XCTFail("opened a TDF that names https://kas.example.com")
            } catch {
                XCTAssertEqual(error as? CatalogTDFError, .untrustedKAS)
            }
        }
        let rewraps = await kas.rewraps
        XCTAssertTrue(rewraps.isEmpty, "the token went to a KAS before the manifest's URLs were checked")
    }

    func testOpenRoundTripsWithAMockedRewrap() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let ztdf = try await sealer.seal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)

        let opened = try await sealer.open(ztdf, token: Self.token)

        XCTAssertEqual(opened, Self.document)
        let rewraps = await kas.rewraps
        XCTAssertEqual(rewraps.map { $0.kasURL }, [URL(string: Self.kasURL)!])
        XCTAssertEqual(rewraps.map { $0.token }, [Self.token])
    }

    func testOpenSurfacesARewrapDenial() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let ztdf = try await sealer.seal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)
        await kas.deny(with: KASRewrapError.accessDenied("permission_denied: forbidden"))

        do {
            _ = try await sealer.open(ztdf, token: Self.token)
            XCTFail("opened a TDF whose rewrap the KAS denied")
        } catch KASRewrapError.accessDenied(let reason) {
            // Unchanged, so a caller can tell a denial from an expired token (`authenticationFailed`).
            XCTAssertEqual(reason, "permission_denied: forbidden")
        } catch {
            XCTFail("the denial became \(error)")
        }
    }

    func testOpenRejectsATamperedPayload() async throws {
        let sealer = CatalogTDFSealer(kas: FakeKAS(), trusted: .test)
        let ztdf = try await sealer.seal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)
        var container = try TDFLoader().load(from: ztdf)
        // The first ciphertext byte, after the segment's 12-byte nonce. The archive is rebuilt, so its CRC is right.
        container.payload[container.payload.startIndex + 12] ^= 0x01
        let tampered = try container.serializedData()

        do {
            let opened = try await sealer.open(tampered, token: Self.token)
            XCTFail("a tampered payload opened as \(opened.count) bytes")
        } catch {
            // AES-GCM refuses it; the error is CryptoKit's.
        }
    }

    func testEachSealHasAFreshPolicyID() async throws {
        let sealer = CatalogTDFSealer(kas: FakeKAS(), trusted: .test)
        var ids: [String] = []
        for _ in 0 ..< 2 {
            let ztdf = try await sealer.seal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)
            let id = try XCTUnwrap(CatalogTDFManifest(ztdf: ztdf)?.policyID)
            XCTAssertNotNil(UUID(uuidString: id), "\(id) is not a UUID")
            XCTAssertEqual(id, id.lowercased())
            ids.append(id)
        }
        XCTAssertNotEqual(ids[0], ids[1])
    }

    func testSealCarriesTheGivenBodyAndKASByteForByte() async throws {
        // Unsorted keys, stray spaces and an escaped slash: a re-serialized body would lose all three.
        let attribute = #""https:\/\/patreon.arkavo.com/attr/campaign/value/1234567""#
        let body = Data(#"{ "dissem" : [ ], "dataAttributes" : [ { "attribute" : \#(attribute) } ] }"#.utf8)
        let kasURL = "https://platform.arkavo.net:443/kas"
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)

        let ztdf = try await sealer.seal(Data("{}".utf8), policy: CatalogTDFPolicy(body: body, kasURL: kasURL),
                                         mimeType: CatalogEntryMetadata.mimeType)

        let manifest = try XCTUnwrap(CatalogTDFManifest(ztdf: ztdf))
        let id = try XCTUnwrap(manifest.policyID)
        XCTAssertEqual(try Self.policyJSON(of: ztdf), Data(#"{"uuid":"\#(id)","body":"#.utf8) + body + Data("}".utf8))
        XCTAssertEqual(manifest.kasURLs, [kasURL])
        let keyRequests = await kas.keyRequests
        XCTAssertEqual(keyRequests.map(\.absoluteString), [kasURL])
    }

    func testMetadataSealedUnderARecordingsPolicyPassesTheCheck() async throws {
        let recordingJSON = CatalogFixtures.recordingManifest
        let information = try XCTUnwrap(
            (JSONSerialization.jsonObject(with: recordingJSON) as? [String: Any])?["encryptionInformation"] as? [String: Any])
        let recordingPolicy = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: XCTUnwrap(information["policy"] as? String))))
                as? [String: Any])
        XCTAssertNotNil(recordingPolicy["arkavo:classification"], "the fixture should carry what the metadata must not copy")
        let body = try JSONSerialization.data(withJSONObject: XCTUnwrap(recordingPolicy["body"]))
        let kasURL = try XCTUnwrap((information["keyAccess"] as? [[String: Any]])?.first?["url"] as? String)
        let payload = try CatalogEntryMetadata(
            contentID: CatalogFixtures.policyID, version: 1, payloadHash: CatalogFixtures.hashA, title: "Studio session",
            publishedAt: CatalogFixtures.publishedAt, attributeFQNs: [CatalogFixtures.campaignFQN]).encoded()
        let sealer = CatalogTDFSealer(kas: FakeKAS(), trusted: .test)

        let ztdf = try await sealer.seal(payload, policy: CatalogTDFPolicy(body: body, kasURL: kasURL),
                                         mimeType: CatalogEntryMetadata.mimeType)

        let metadata = try XCTUnwrap(CatalogTDFManifest(ztdf: ztdf))
        let recording = try XCTUnwrap(CatalogTDFManifest(manifestJSON: recordingJSON))
        XCTAssertNoThrow(try CatalogPublicationCheck.check(metadata: metadata, recording: recording))
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.policyJSON(of: ztdf)) as? [String: Any])
        XCTAssertEqual(policy.keys.sorted(), ["body", "uuid"])
        XCTAssertNotEqual(metadata.policyID, recording.policyID)
    }

    func testManifestOfArchiveMatchesManifestOfBytes() throws {
        // A recording-shaped archive: a manifest's exact bytes beside a playlist.
        let manifest = CatalogFixtures.recordingManifest
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CatalogTDFTests-\(UUID().uuidString).tdf")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let archive = try ZIPFoundation.Archive(url: url, accessMode: .create)
        for (name, data) in [("manifest.json", manifest), ("master.m3u8", Data("#EXTM3U\n".utf8))] {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position) ..< min(Int(position) + size, data.count))
            }
        }

        let fromArchive = try CatalogTDF.manifestJSON(ofArchiveAt: url)

        XCTAssertEqual(fromArchive, manifest)
        XCTAssertEqual(try CatalogTDF.manifestJSON(of: Data(contentsOf: url)), fromArchive)
    }

    // MARK: - Refusals before any request

    /// Only the packaging makes a recording that can be published.
    func testOnlyACatalogDocumentIsSealed() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        for type in ["video/mp4", "video/quicktime", "application/vnd.apple.mpegurl", "application/octet-stream", ""] {
            do {
                _ = try await sealer.seal(Self.document, policy: Self.envelopePolicy, mimeType: type)
                XCTFail(type)
            } catch {
                XCTAssertEqual(error as? CatalogTDFError, .notACatalogDocument, type)
            }
        }
        let requests = await kas.keyRequests
        XCTAssertEqual(requests.count, 0)
    }

    func testSealRefusesAnUntrustedKASBeforeFetchingItsKey() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        for kasURL in ["https://kas.example.com", "http://platform.arkavo.net", "https://platform.arkavo.net:8443"] {
            do {
                _ = try await sealer.seal(Self.document, policy: CatalogTDFPolicy(body: Self.envelopeBody, kasURL: kasURL),
                                          mimeType: CatalogEnvelope.mimeType)
                XCTFail("sealed to \(kasURL)")
            } catch {
                XCTAssertEqual(error as? CatalogTDFError, .untrustedKAS, kasURL)
            }
        }
        let keyRequests = await kas.keyRequests
        XCTAssertTrue(keyRequests.isEmpty)
    }

    func testSealRefusesABodyThatIsNotOneJSONObject() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        // An object with more after it, an array, a truncated object, nothing, and an object OpenTDFKit refuses (neither
        // `dataAttributes` nor `dissem`).
        for body in [#"{"dissem":[]},"extra":{}"#, "[]", #"{"dissem":[]"#, "", "{}"] {
            do {
                _ = try await sealer.seal(Self.document, policy: CatalogTDFPolicy(body: Data(body.utf8), kasURL: Self.kasURL),
                                          mimeType: CatalogEnvelope.mimeType)
                XCTFail("sealed with the body \(body)")
            } catch {
                XCTAssertEqual(error as? CatalogTDFError, .invalidPolicy, body)
            }
        }
        let keyRequests = await kas.keyRequests
        XCTAssertTrue(keyRequests.isEmpty)
    }

    func testDiscoveredEndpointsMustBeOnTheTrustedKAS() throws {
        for elsewhere in [Self.wellKnown(connect: "https://kas.example.com"),
                          Self.wellKnown(uri: "https://kas.example.com", connect: "https://platform.arkavo.net")] {
            XCTAssertThrowsError(try OpenTDFCatalogKASClient.trustedEndpoints(discovered: .success(elsewhere), trusted: .test)) {
                XCTAssertEqual($0 as? CatalogTDFError, .untrustedKAS)
            }
        }

        let advertised = try OpenTDFCatalogKASClient.trustedEndpoints(
            discovered: .success(Self.wellKnown(connect: "https://platform.arkavo.net", rest: "https://platform.arkavo.net")),
            trusted: .test)
        XCTAssertEqual(advertised.endpoints, KasEndpoints(rewrapURL: "https://platform.arkavo.net/kas.AccessService/Rewrap",
                                                          publicKeyURL: "https://platform.arkavo.net/kas.AccessService/PublicKey",
                                                          transport: .connect))
        // A document that is missing or advertises only REST gives the Connect routes under the platform's own URL.
        let others: [Result<OpenTDFConfiguration, any Error>] = [
            .success(Self.wellKnown(connect: nil, rest: "https://platform.arkavo.net")),
            .failure(URLError(.notConnectedToInternet)),
        ]
        for discovered in others {
            let endpoints = try OpenTDFCatalogKASClient.trustedEndpoints(discovered: discovered, trusted: .test).endpoints
            XCTAssertEqual(endpoints, advertised.endpoints)
        }
    }

    // MARK: - Bulk open

    /// `count` small JSON documents sealed at the KAS, and their plaintexts.
    private static func sealed(_ count: Int, with sealer: CatalogTDFSealer) async throws -> (documents: [Data], ztdfs: [Data]) {
        var documents: [Data] = []
        var ztdfs: [Data] = []
        for index in 0 ..< count {
            let document = Data(#"{"n":\#(index)}"#.utf8)
            documents.append(document)
            ztdfs.append(try await sealer.seal(document, policy: envelopePolicy, mimeType: CatalogEntryMetadata.mimeType))
        }
        return (documents, ztdfs)
    }

    /// `ztdf` with its key access objects changed by `change`.
    private static func rewritingKeyAccess(_ ztdf: Data, _ change: (inout [TDFKeyAccessObject]) -> Void) throws -> Data {
        var container = try TDFLoader().load(from: ztdf)
        change(&container.manifest.encryptionInformation.keyAccess)
        return try container.serializedData()
    }

    func testOpenAllSendsEveryTDFInOneBulkRewrap() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let (documents, ztdfs) = try await Self.sealed(3, with: sealer)

        let opened = try await sealer.openAll(ztdfs, token: Self.token)

        XCTAssertEqual(opened, documents.map { Optional($0) })
        let bulk = await kas.bulkRewraps
        XCTAssertEqual(bulk.map(\.kasURLs), [Array(repeating: [Self.kasURL], count: 3)], "one call, every TDF in order")
        XCTAssertEqual(bulk.map(\.token), [Self.token])
        let single = await kas.rewraps
        XCTAssertTrue(single.isEmpty, "no rewrap per TDF")
    }

    func testOpenAllSendsNoTokenForATDFNamingAnotherKAS() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let (documents, ztdfs) = try await Self.sealed(3, with: sealer)
        // The only key access object names another host; or the trusted KAS first, then another host.
        let elsewhere = try Self.rewritingKeyAccess(ztdfs[1]) { $0[0].url = "https://kas.example.com" }
        let stray = try Self.rewritingKeyAccess(ztdfs[2]) { keyAccess in
            var other = keyAccess[0]
            other.url = "https://kas.example.com"
            keyAccess.append(other)
        }

        let opened = try await sealer.openAll([ztdfs[0], elsewhere, stray], token: Self.token)

        XCTAssertEqual(opened, [documents[0], nil, nil])
        var bulk = await kas.bulkRewraps
        XCTAssertEqual(bulk.map(\.kasURLs), [[[Self.kasURL]]], "only the TDF whose every URL is the trusted KAS's was sent")

        // Every TDF names another KAS, or isn't a TDF at all: no call, so the token goes nowhere.
        let none = try await sealer.openAll([elsewhere, stray, Data("not a tdf".utf8)], token: Self.token)
        XCTAssertEqual(none, [nil, nil, nil])
        bulk = await kas.bulkRewraps
        XCTAssertEqual(bulk.count, 1, "no second call")
        let empty = try await sealer.openAll([], token: Self.token)
        XCTAssertEqual(empty, [])
        bulk = await kas.bulkRewraps
        XCTAssertEqual(bulk.count, 1)
    }

    func testOpenAllGivesEachTDFItsOwnOutcome() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let (documents, ztdfs) = try await Self.sealed(4, with: sealer)
        await kas.answer(.denied, at: 1)
        await kas.answer(.failed(.tamperSuspected), at: 2)
        await kas.answer(.permitted(SymmetricKey(size: .bits256)), at: 3)  // a key that doesn't open the payload

        let opened = try await sealer.openAll(ztdfs, token: Self.token)

        XCTAssertEqual(opened, [documents[0], nil, nil, nil], "a denial or failure is that TDF's alone")
    }

    func testOpenAllPassesAWholeCallFailureThrough() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let (_, ztdfs) = try await Self.sealed(2, with: sealer)
        await kas.failBulk(with: BulkRewrapError.authenticationFailed)

        do {
            _ = try await sealer.openAll(ztdfs, token: Self.token)
            XCTFail("a failed bulk call opened")
        } catch {
            XCTAssertEqual(error as? BulkRewrapError, .authenticationFailed)
        }
    }

    func testOpenAllFailsWhenOneRequestOfTheBulkRewrapFailsAsAWhole() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let (_, ztdfs) = try await Self.sealed(3, with: sealer)
        // OpenTDFKit split the call, and the request holding the second TDF failed while the others' stood.
        await kas.answer(.requestFailed(BulkRewrapError.accessCheckUnavailable), at: 1)

        do {
            _ = try await sealer.openAll(ztdfs, token: Self.token)
            XCTFail("a bulk rewrap with a failed request opened")
        } catch {
            XCTAssertEqual(error as? BulkRewrapError, .accessCheckUnavailable, "the request's error, unchanged")
        }
    }

    // MARK: - TDFs sealed with an RSA key

    func testACatalogSealedWithRSAStillOpens() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let legacy = try CatalogTestKAS.legacyRSASeal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)
        XCTAssertEqual(try TDFLoader().load(from: legacy).manifest.encryptionInformation.keyAccess.map(\.type), [.wrapped])

        let opened = try await sealer.open(legacy, token: Self.token)

        XCTAssertEqual(opened, Self.document)
        let rewraps = await kas.rewraps
        XCTAssertEqual(rewraps.map { $0.kasURL }, [URL(string: Self.kasURL)!])
        XCTAssertEqual(rewraps.map { $0.token }, [Self.token])
    }

    func testOpenAllOpensRSAAndMLKEMSealedTDFsInOneBulkRewrap() async throws {
        let kas = FakeKAS()
        let sealer = CatalogTDFSealer(kas: kas, trusted: .test)
        let (documents, sealed) = try await Self.sealed(2, with: sealer)
        let legacyDocument = Data(#"{"n":"rsa"}"#.utf8)
        let legacy = try CatalogTestKAS.legacyRSASeal(legacyDocument, policy: Self.envelopePolicy,
                                                      mimeType: CatalogEntryMetadata.mimeType)
        let ztdfs = [sealed[0], legacy, sealed[1]]
        let types = try ztdfs.map { try TDFLoader().load(from: $0).manifest.encryptionInformation.keyAccess.map(\.type) }
        XCTAssertEqual(types, [[.mlkemWrapped], [.wrapped], [.mlkemWrapped]])

        let opened = try await sealer.openAll(ztdfs, token: Self.token)

        XCTAssertEqual(opened, [documents[0], legacyDocument, documents[1]])
        let bulk = await kas.bulkRewraps
        XCTAssertEqual(bulk.map(\.kasURLs), [Array(repeating: [Self.kasURL], count: 3)], "one call, both kinds, in order")
    }

    func testAnOversizedBulkRequestIsSplitInHalves() async throws {
        var calls: [[Int]] = []
        let outcomes = try await OpenTDFCatalogKASClient.splittingOversized(Array(0 ..< 5)) { part in
            calls.append(part)
            guard part.count <= 2 else { throw BulkRewrapError.requestTooLarge(part.count * 1_000_000) }
            return part.map { $0 == 3 ? .denied : .failed(.noResult) }
        }
        XCTAssertEqual(calls, [[0, 1, 2, 3, 4], [0, 1], [2, 3, 4], [2], [3, 4]], "halves until each part fits")
        XCTAssertEqual(outcomes.count, 5)
        XCTAssertEqual(outcomes.map { if case .denied = $0 { true } else { false } }, [false, false, false, true, false],
                       "outcomes stay in input order")

        // One TDF too large on its own, and any other failure, pass through.
        for failure in [BulkRewrapError.requestTooLarge(9), .forbidden] {
            var attempts = 0
            do {
                _ = try await OpenTDFCatalogKASClient.splittingOversized([0]) { _ -> [BulkRewrapOutcome] in
                    attempts += 1
                    throw failure
                }
                XCTFail("\(failure): expected it to pass through")
            } catch {
                XCTAssertEqual(error as? BulkRewrapError, failure)
            }
            XCTAssertEqual(attempts, 1)
        }
        var forbiddenCalls = 0
        do {
            _ = try await OpenTDFCatalogKASClient.splittingOversized([0, 1, 2]) { _ -> [BulkRewrapOutcome] in
                forbiddenCalls += 1
                throw BulkRewrapError.forbidden
            }
        } catch {}
        XCTAssertEqual(forbiddenCalls, 1, "only a request too large is split")
    }

    func testAKeyAnswerThatIsNotAnMLKEM1024KeyWithAKidIsAKASPublicKeyError() async throws {
        /// A PublicKey answer of `publicKey` and `kid`; a nil `kid` leaves the field out.
        func answer(_ publicKey: String, kid: Any? = CatalogTestKAS.kid) throws -> Data {
            var object: [String: Any] = ["publicKey": publicKey]
            if let kid { object["kid"] = kid }
            return try JSONSerialization.data(withJSONObject: object)
        }
        let mlkem = CatalogTestKAS.publicKeyPEM
        // The SPKI builder gives OpenTDFKit's exact ML-KEM-1024 PEM under the ML-KEM-1024 OID, so the ML-KEM-768 answer
        // below is a well-formed key of the other parameter set, not a malformed one.
        let mlkem1024 = try MLKEM1024.PrivateKey().publicKey
        XCTAssertEqual(Self.mlkemPublicKeyPEM(oidLastArc: 0x03, rawKey: mlkem1024.rawRepresentation),
                       TDFCrypto.mlkem1024PublicKeyPEM(mlkem1024))
        let cases: [(String, Int, Data)] = [
            ("404", 404, Data("{}".utf8)), ("401", 401, Data("{}".utf8)), ("not JSON", 200, Data("<html>".utf8)),
            ("not a key", 200, try answer("not a key")),
            ("an EC key", 200, try answer(P256.Signing.PrivateKey().publicKey.pemRepresentation)),
            ("an RSA-2048 key", 200, try answer(CatalogTestKAS.makeRSAKeyPair(bits: 2048).publicPEM, kid: "r1")),
            ("an ML-KEM-768 key", 200, try answer(Self.mlkem768PublicKeyPEM())),
            ("no kid", 200, try answer(mlkem, kid: nil)), ("a null kid", 200, try answer(mlkem, kid: NSNull())),
            ("an empty kid", 200, try answer(mlkem, kid: "")), ("a blank kid", 200, try answer(mlkem, kid: " \n")),
        ]
        for (reason, status, body) in cases {
            let transport = RecordingTransport { _ in (status, body) }
            let client = OpenTDFCatalogKASClient(
                trusted: .test, transport: transport.sending, wellKnown: { Self.wellKnown(connect: "https://platform.arkavo.net") })
            do {
                _ = try await client.publicKey(for: URL(string: Self.kasURL)!)
                XCTFail("\(reason): expected a refusal")
            } catch {
                XCTAssertEqual(error as? CatalogTDFError, .kasPublicKey, reason)
            }
            XCTAssertEqual(transport.requests.map(\.httpBody), [Self.publicKeyRequestBody],
                           "\(reason): one request, for mlkem:1024, and no other algorithm asked for after it")
        }

        // An ML-KEM-1024 key with its kid is the key, as the KAS sent it.
        let accepted = try answer(mlkem)
        let client = OpenTDFCatalogKASClient(
            trusted: .test, transport: RecordingTransport { _ in (200, accepted) }.sending,
            wellKnown: { Self.wellKnown(connect: "https://platform.arkavo.net") })
        let key = try await client.publicKey(for: URL(string: Self.kasURL)!)
        XCTAssertEqual(key, CatalogKASPublicKey(pem: mlkem, kid: CatalogTestKAS.kid))

        // A 5xx is no refusal of the key: the KAS's error passes through unchanged.
        for status in [500, 503] {
            let client = OpenTDFCatalogKASClient(
                trusted: .test, transport: RecordingTransport { _ in (status, Data("{}".utf8)) }.sending,
                wellKnown: { Self.wellKnown(connect: "https://platform.arkavo.net") })
            do {
                _ = try await client.publicKey(for: URL(string: Self.kasURL)!)
                XCTFail("\(status): expected the KAS's error")
            } catch {
                XCTAssertNil(error as? CatalogTDFError, "\(status): \(error)")
                guard case .httpError(let answered, _)? = error as? KASRewrapError else { return XCTFail("\(status): \(error)") }
                XCTAssertEqual(answered, status)
            }
        }
    }

    func testAnRSAKeyIsAKASPublicKeyErrorWithNoRSAFallbackAndNothingIsSealed() async throws {
        func sealer(answering pem: String, kid: String) throws -> (CatalogTDFSealer, RecordingTransport) {
            let answer = try JSONSerialization.data(withJSONObject: ["publicKey": pem, "kid": kid])
            let transport = RecordingTransport { _ in (200, answer) }
            let client = OpenTDFCatalogKASClient(
                trusted: .test, transport: transport.sending, wellKnown: { Self.wellKnown(connect: "https://platform.arkavo.net") })
            return (CatalogTDFSealer(kas: client, trusted: .test), transport)
        }

        // An RSA key from a 200 is refused whatever its size: 2048 bits, which an RSA seal would take, and 1024.
        for bits in [2048, 1024] {
            let (rsa, transport) = try sealer(answering: CatalogTestKAS.makeRSAKeyPair(bits: bits).publicPEM, kid: "r1")
            do {
                let sealed = try await rsa.seal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)
                XCTFail("sealed to a \(bits)-bit RSA key: \(sealed.count) bytes")
            } catch {
                XCTAssertEqual(error as? CatalogTDFError, .kasPublicKey, "\(bits) bits")
            }
            XCTAssertEqual(transport.requests.map(\.httpBody), [Self.publicKeyRequestBody],
                           "\(bits) bits: the mlkem:1024 key request is the only one; nothing asks for RSA or is sent after it")
        }

        // The same flow with an ML-KEM-1024 key seals to it, so the refusals above are the key's type.
        let (mlkem, _) = try sealer(answering: CatalogTestKAS.publicKeyPEM, kid: CatalogTestKAS.kid)
        let ztdf = try await mlkem.seal(Self.document, policy: Self.envelopePolicy, mimeType: CatalogEnvelope.mimeType)
        let keyAccess = try TDFLoader().load(from: ztdf).manifest.encryptionInformation.keyAccess
        XCTAssertEqual(keyAccess.map(\.type), [.mlkemWrapped])
        XCTAssertEqual(keyAccess.map(\.kid), [CatalogTestKAS.kid])
        let opened = try await CatalogTestKAS.plaintext(of: ztdf)
        XCTAssertEqual(opened, Self.document)
    }

    func testTheClientDiscoversOnceAndSendsTheBulkRewrapToTheTrustedEndpoint() async throws {
        let publicKey = try await CatalogTestKAS().publicKey(for: URL(string: Self.kasURL)!)
        let keyAnswer = try JSONSerialization.data(withJSONObject: ["publicKey": publicKey.pem, "kid": publicKey.kid])
        let transport = RecordingTransport { request in
            request.url?.path == "/kas.AccessService/PublicKey" ? (200, keyAnswer) : (401, Data("{}".utf8))
        }
        let discoveries = Counter()
        let document = Self.wellKnown(connect: "https://platform.arkavo.net")
        let client = OpenTDFCatalogKASClient(
            trusted: .test, transport: transport.sending, wellKnown: { discoveries.increment(); return document })
        let sealer = CatalogTDFSealer(kas: FakeKAS(), trusted: .test)
        let (_, ztdfs) = try await Self.sealed(2, with: sealer)
        let manifests = try ztdfs.map { try TDFLoader().load(from: $0).manifest }

        for _ in 0 ..< 2 {
            do {
                _ = try await client.rewrapAll(manifests, token: Self.token)
                XCTFail("the stub KAS answers 401")
            } catch {
                XCTAssertEqual(error as? BulkRewrapError, .authenticationFailed)
            }
        }
        let first = try await client.publicKey(for: URL(string: Self.kasURL)!)
        let second = try await client.publicKey(for: URL(string: Self.kasURL)!)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first, publicKey)
        XCTAssertEqual(discoveries.count, 1, "one well-known discovery for the client's life")
        let requests = transport.requests
        let rewrap = "https://platform.arkavo.net/kas.AccessService/Rewrap"
        let key = "https://platform.arkavo.net/kas.AccessService/PublicKey"
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, [rewrap, rewrap, key, key],
                       "one request per bulk rewrap for both TDFs; only the discovery is kept, so the key is asked each time")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer \(Self.token)")
        XCTAssertNil(requests[2].value(forHTTPHeaderField: "Authorization"), "the key request carries no token")
        XCTAssertEqual(requests[2...].map(\.httpBody), [Self.publicKeyRequestBody, Self.publicKeyRequestBody])
    }

    /// Answers the request of `route` with `answer` and any other with what the KAS would say.
    private static func kas(_ route: String, _ requests: RecordedRequests = RecordedRequests(),
                            wait: @escaping @Sendable (TimeInterval) async throws -> Void
                                = { _ in try await Task.sleep(for: .seconds(600)) },
                            _ answer: @escaping @Sendable (URLRequest) -> PublishingTransport.Answer) -> PublishingTransport {
        .streaming(wait: wait) { request in
            requests.add(request)
            if request.url?.path == route { return answer(request) }
            let isKey = request.url?.path == "/kas.AccessService/PublicKey"
            let body = isKey ? try JSONSerialization.data(withJSONObject: ["publicKey": CatalogTestKAS.publicKeyPEM, "kid": CatalogTestKAS.kid])
                : Data()
            return .whole(body, HTTPURLResponse(url: request.url!, statusCode: isKey ? 200 : 404, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static let routes = (wellKnown: "/.well-known/opentdf-configuration", key: "/kas.AccessService/PublicKey",
                                 rewrap: "/kas.AccessService/Rewrap")

    private static func error(_ run: @escaping @Sendable () async throws -> Void) async -> (any Error)? {
        do {
            try await ending(run)
            return nil
        } catch {
            return error
        }
    }

    /// The platform's document is asked for as OpenTDFKit asks, and used.
    func testTheClientReadsThePlatformsDocumentOverItsTransport() async throws {
        let requests = RecordedRequests()
        let document = try JSONEncoder().encode(Self.wellKnown(connect: "https://platform.arkavo.net/connect"))
        let transport = Self.kas(Self.routes.wellKnown, requests) { request in
            .whole(document, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = OpenTDFCatalogKASClient(trusted: .test, transport: transport)
        _ = try? await client.publicKey(for: URL(string: Self.kasURL)!)
        _ = try? await client.publicKey(for: URL(string: Self.kasURL)!)

        let sent = requests.all
        XCTAssertEqual(sent.map { "\($0.httpMethod ?? "") \($0.url?.absoluteString ?? "")" }, [
            "GET https://platform.arkavo.net/.well-known/opentdf-configuration",
            "POST https://platform.arkavo.net/connect/kas.AccessService/PublicKey",
            "POST https://platform.arkavo.net/connect/kas.AccessService/PublicKey",
        ], "asked for once, and its routes used")
        XCTAssertEqual(sent.first?.allHTTPHeaderFields, ["Accept": "application/json"])
        XCTAssertEqual(sent.first?.timeoutInterval, 30)
    }

    /// A KAS answer without an end is let go at its route's limit, and reads as one that can't be used.
    func testAKASAnswerWithoutAnEndIsNoAnswer() async throws {
        let sealer = CatalogTDFSealer(kas: FakeKAS(), trusted: .test)
        let (_, ztdfs) = try await Self.sealed(2, with: sealer)
        let manifests = try ztdfs.map { try TDFLoader().load(from: $0).manifest }
        let kasURL = URL(string: Self.kasURL)!

        let undiscovered = OpenTDFCatalogKASClient(trusted: .test, transport: Self.kas(Self.routes.wellKnown) { .endless(to: $0) })
        let key = try await ending { try await undiscovered.publicKey(for: kasURL) }
        XCTAssertEqual(key.pem, CatalogTestKAS.publicKeyPEM, "the routes under the platform's own URL are used")

        let keyless = OpenTDFCatalogKASClient(trusted: .test, transport: Self.kas(Self.routes.key) { .endless(to: $0) })
        let noKey = await Self.error { _ = try await keyless.publicKey(for: kasURL) }
        XCTAssertEqual(noKey as? CatalogTDFError, .kasPublicKey)

        let endless = OpenTDFCatalogKASClient(trusted: .test, transport: Self.kas(Self.routes.rewrap) { .endless(to: $0) })
        let one = await Self.error { _ = try await endless.rewrap(manifests[0], at: kasURL, token: Self.token) }
        guard case .invalidResponse? = one as? KASRewrapError else { return XCTFail("\(String(describing: one))") }
        let all = await Self.error { _ = try await endless.rewrapAll(manifests, token: Self.token) }
        guard case .invalidResponse? = all as? KASRewrapError else { return XCTFail("\(String(describing: all))") }

        // A refusal without an end is the refusal.
        let refusing = OpenTDFCatalogKASClient(trusted: .test, transport: Self.kas(Self.routes.rewrap) { request in
            .parts(401, to: request) { Data(repeating: 0x20, count: 4_096) }
        })
        let refused = await Self.error { _ = try await refusing.rewrapAll(manifests, token: Self.token) }
        XCTAssertEqual(refused as? BulkRewrapError, .authenticationFailed)
    }

    /// Each KAS request has its route's time, however its answer trickles in.
    func testAKASAnswerThatDoesNotEndRunsOutOfTime() async throws {
        let sealer = CatalogTDFSealer(kas: FakeKAS(), trusted: .test)
        let (_, ztdfs) = try await Self.sealed(20, with: sealer)
        let manifests = try ztdfs.map { try TDFLoader().load(from: $0).manifest }
        let kasURL = URL(string: Self.kasURL)!
        let calls: [(route: String, seconds: TimeInterval, run: @Sendable (OpenTDFCatalogKASClient) async throws -> Void)] = [
            (Self.routes.wellKnown, 30, { _ = try await $0.publicKey(for: kasURL) }),
            (Self.routes.key, 30, { _ = try await $0.publicKey(for: kasURL) }),
            (Self.routes.rewrap, 120, { _ = try await $0.rewrap(manifests[0], at: kasURL, token: Self.token) }),
            (Self.routes.rewrap, 120, { _ = try await $0.rewrapAll(manifests, token: Self.token) }),
        ]
        for (route, seconds, run) in calls {
            let requests = RecordedRequests()
            let limits = Mutex<[TimeInterval]>([])
            let stalls = Mutex(false)
            // Only the time of a request that stalls runs out.
            let client = OpenTDFCatalogKASClient(trusted: .test, transport: Self.kas(route, requests, wait: { seconds in
                limits.withLock { $0.append(seconds) }
                while !stalls.withLock({ stalls in
                    defer { stalls = false }
                    return stalls
                }) { try await Task.sleep(for: .milliseconds(1)) }
            }) { request in
                stalls.withLock { $0 = true }
                return .stalled(to: request)
            })
            let failure = await Self.error { try await run(client) }
            let asked = limits.withLock { $0 }
            if route == Self.routes.wellKnown {
                XCTAssertNil(failure, "the routes under the platform's own URL are used")
            } else {
                XCTAssertEqual((failure as? URLError)?.code, .timedOut, "\(route): \(String(describing: failure))")
            }
            XCTAssertTrue(asked.contains(seconds), "\(route): \(asked)")
            XCTAssertEqual(requests.all.count { $0.url?.path == route }, 1,
                           "\(route): a call that is split ends with the first of its requests that runs out of time")
        }
    }

    func testTheClientSendsNothingToADiscoveredKASOnAnotherHost() async throws {
        let transport = RecordingTransport { _ in (200, Data("{}".utf8)) }
        let client = OpenTDFCatalogKASClient(
            trusted: .test, transport: transport.sending, wellKnown: { Self.wellKnown(connect: "https://kas.example.com") })
        let sealer = CatalogTDFSealer(kas: FakeKAS(), trusted: .test)
        let (_, ztdfs) = try await Self.sealed(1, with: sealer)
        let manifest = try TDFLoader().load(from: ztdfs[0]).manifest

        do {
            _ = try await client.rewrapAll([manifest], token: Self.token)
            XCTFail("sent the token to another host")
        } catch {
            XCTAssertEqual(error as? CatalogTDFError, .untrustedKAS)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    /// A well-known document naming `uri` as the KAS, with Connect routes at `connect` and REST routes at `rest`.
    private static func wellKnown(uri: String = "https://platform.arkavo.net", connect: String?,
                                  rest: String? = nil) -> OpenTDFConfiguration {
        OpenTDFConfiguration(
            kas: KasConfig(uri: uri, algorithms: ["mlkem:1024"],
                           publicKeyURL: rest.map { "\($0)/kas/v2/kas_public_key" }, rewrapURL: rest.map { "\($0)/kas/v2/rewrap" },
                           connectPublicKeyURL: connect.map { "\($0)/kas.AccessService/PublicKey" },
                           connectRewrapURL: connect.map { "\($0)/kas.AccessService/Rewrap" }),
            idp: nil, platformIssuer: nil)
    }

    // MARK: - Helpers

    /// The body of every PublicKey request: the ML-KEM-1024 key, and no other.
    private static let publicKeyRequestBody: Data? = Data(#"{"algorithm":"mlkem:1024"}"#.utf8)

    /// An ML-KEM public key as an SPKI PEM under OID 2.16.840.1.101.3.4.4.`oidLastArc` (2 for ML-KEM-768, 3 for
    /// ML-KEM-1024), with no parameters.
    private static func mlkemPublicKeyPEM(oidLastArc: UInt8, rawKey: Data) -> String {
        let oid = Data([0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x04, oidLastArc])
        let algorithm = CatalogTestKAS.der(0x30, CatalogTestKAS.der(0x06, oid))
        let spki = CatalogTestKAS.der(0x30, algorithm + CatalogTestKAS.der(0x03, Data([0x00]) + rawKey))
        return CatalogTestKAS.pem("PUBLIC KEY", spki)
    }

    /// A fresh ML-KEM-768 public key as an SPKI PEM: a key a KAS must not answer.
    private static func mlkem768PublicKeyPEM() throws -> String {
        mlkemPublicKeyPEM(oidLastArc: 0x02, rawKey: try MLKEM768.PrivateKey().publicKey.rawRepresentation)
    }

    /// `encryptionInformation.policy` of a ZTDF's manifest, base64-decoded: the policy JSON exactly as sealed.
    private static func policyJSON(of ztdf: Data) throws -> Data {
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: CatalogTDF.manifestJSON(of: ztdf)) as? [String: Any])
        let information = try XCTUnwrap(manifest["encryptionInformation"] as? [String: Any])
        return try XCTUnwrap(Data(base64Encoded: XCTUnwrap(information["policy"] as? String)))
    }
}

/// A KAS holding `CatalogTestKAS`'s keys. It answers the ML-KEM-1024 public key with its kid, and its rewrap unwraps the
/// first key access object's DEK with the key the object's type names (`CatalogTestKAS.unwrap`: `mlkem-wrapped` or
/// RSA `wrapped`), or throws the denial it was given. It records every call.
private actor FakeKAS: CatalogKASClient {
    private var denial: (any Error)?
    private var bulkAnswers: [Int: BulkRewrapOutcome] = [:]
    private var bulkFailure: (any Error)?
    private(set) var keyRequests: [URL] = []
    private(set) var rewraps: [(kasURL: URL, token: String)] = []
    /// Each bulk rewrap: every manifest's key access URLs, in order, and the token.
    private(set) var bulkRewraps: [(kasURLs: [[String]], token: String)] = []

    func deny(with error: any Error) {
        denial = error
    }

    /// The outcome the next bulk rewraps give the manifest at `index`, instead of its DEK.
    func answer(_ outcome: BulkRewrapOutcome, at index: Int) {
        bulkAnswers[index] = outcome
    }

    /// Every later bulk rewrap fails as a whole with `error`.
    func failBulk(with error: any Error) {
        bulkFailure = error
    }

    func publicKey(for kasURL: URL) -> CatalogKASPublicKey {
        keyRequests.append(kasURL)
        return CatalogKASPublicKey(pem: CatalogTestKAS.publicKeyPEM, kid: CatalogTestKAS.kid)
    }

    func rewrap(_ manifest: TDFManifest, at kasURL: URL, token: String) throws -> SymmetricKey {
        rewraps.append((kasURL, token))
        if let denial { throw denial }
        guard let keyAccess = manifest.encryptionInformation.keyAccess.first else { throw KASRewrapError.emptyResponse }
        return try CatalogTestKAS.unwrap(keyAccess)
    }

    func rewrapAll(_ manifests: [TDFManifest], token: String) throws -> [BulkRewrapOutcome] {
        bulkRewraps.append((manifests.map { $0.encryptionInformation.keyAccess.map(\.url) }, token))
        if let bulkFailure { throw bulkFailure }
        return try manifests.enumerated().map { index, manifest in
            if let answer = bulkAnswers[index] { return answer }
            guard let keyAccess = manifest.encryptionInformation.keyAccess.first else { return .failed(.noKeyAccess) }
            return .permitted(try CatalogTestKAS.unwrap(keyAccess))
        }
    }
}

/// Every request sent, in order.
private final class RecordedRequests: Sendable {
    private let requests = Mutex<[URLRequest]>([])

    var all: [URLRequest] { requests.withLock { $0 } }
    func add(_ request: URLRequest) { requests.withLock { $0.append(request) } }
}

/// Records every request and answers it with `answer`'s status and body.
private final class RecordingTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let answer: @Sendable (URLRequest) -> (Int, Data)

    init(answer: @escaping @Sendable (URLRequest) -> (Int, Data)) {
        self.answer = answer
    }

    var requests: [URLRequest] { lock.withLock { recorded } }

    var sending: PublishingTransport {
        PublishingTransport { request in
            self.lock.withLock { self.recorded.append(request) }
            let (status, body) = self.answer(request)
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

/// A thread-safe count.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func increment() { lock.withLock { value += 1 } }
}

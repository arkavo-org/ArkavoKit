import AVFoundation
import Foundation
import Security
import Synchronization
import Testing
@testable import ArkavoSocial
@testable import ArkavoMediaKit

/// Integration tests for FairPlay, from content encryption through key delivery. The tests that ask the server itself run
/// only when the environment says so: ARKAVO_LIVE_TESTS for the public endpoints, ARKAVO_TOKEN for a session. Neither is
/// set in CI, and every other test runs without the network.
@Suite("FairPlay E2E Integration Tests")
struct FairPlayE2EIntegrationTests {

    // MARK: - Configuration

    let serverURL = URL(string: "https://platform.arkavo.net")!

    /// An identity.arkavo.net passkey token. Session start requires one (arkavo-rs binds a
    /// session to the token's subject), so the tests that start a session run only with it.
    static let token = ProcessInfo.processInfo.environment["ARKAVO_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }

    /// Set, to anything, to run the tests of the server's public endpoints.
    static let asksServer = ProcessInfo.processInfo.environment["ARKAVO_LIVE_TESTS"]?.isEmpty == false

    // Test fixtures
    let testSPS = Data([0x67, 0x64, 0x00, 0x1F, 0xAC, 0xD9, 0x40, 0x50,
                        0x05, 0xBB, 0x01, 0x10, 0x00, 0x00, 0x03, 0x00,
                        0x10, 0x00, 0x00, 0x03, 0x03, 0xC0, 0xF1, 0x83,
                        0x19, 0x60])
    let testPPS = Data([0x68, 0xEE, 0x3C, 0x80])

    // MARK: - Server Connectivity Tests

    @Test("Server: KAS public key endpoint accessible",
          .enabled(if: FairPlayE2EIntegrationTests.asksServer, "needs ARKAVO_LIVE_TESTS: asks the server itself"))
    func kasPublicKeyEndpoint() async throws {
        let url = URL(string: "https://platform.arkavo.net/kas/v2/kas_public_key?algorithm=rsa:2048")!
        let (data, response) = try await URLSession.shared.data(from: url)

        guard let http = response as? HTTPURLResponse else {
            Issue.record("Invalid response type")
            return
        }

        #expect(http.statusCode == 200, "KAS endpoint should return 200, got \(http.statusCode)")

        // Parse response
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let publicKey = json?["public_key"] as? String

        #expect(publicKey != nil, "Response should contain public_key")
        #expect(publicKey?.contains("BEGIN PUBLIC KEY") == true, "Should be PEM format")

        print("✅ KAS public key endpoint working")
        print("   Key ID: \(json?["kid"] ?? "unknown")")
    }

    @Test("Server: FairPlay certificate endpoint accessible",
          .enabled(if: FairPlayE2EIntegrationTests.asksServer, "needs ARKAVO_LIVE_TESTS: asks the server itself"))
    func fairPlayCertificateEndpoint() async throws {
        let url = serverURL.appendingPathComponent("media/v1/certificate")
        let (data, response) = try await URLSession.shared.data(from: url)

        guard let http = response as? HTTPURLResponse else {
            Issue.record("Invalid response type")
            return
        }

        #expect(http.statusCode == 200, "Certificate endpoint should return 200, got \(http.statusCode)")
        #expect(data.count > 0, "Certificate data should not be empty")

        print("✅ FairPlay certificate endpoint working")
        print("   Certificate size: \(data.count) bytes")
    }

    @Test("Server: FairPlay session start works",
          .enabled(if: FairPlayE2EIntegrationTests.token != nil, "needs ARKAVO_TOKEN: session start requires a passkey token"))
    func sessionStartEndpoint() async throws {
        let url = serverURL.appendingPathComponent("media/v1/session/start")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(Self.token ?? "")", forHTTPHeaderField: "Authorization")

        let body: [String: Any] = [
            "userId": "e2e-test-user",
            "assetId": "e2e-test-asset-\(UUID().uuidString)",
            "protocol": "fairplay"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            Issue.record("Invalid response type")
            return
        }

        #expect(http.statusCode == 200, "Session start should return 200, got \(http.statusCode)")

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let sessionId = json?["sessionId"] as? String
        let status = json?["status"] as? String

        #expect(sessionId != nil, "Response should contain sessionId")
        #expect(status == "started", "Status should be 'started', got \(status ?? "nil")")

        print("✅ FairPlay session created")
        print("   Session ID: \(sessionId ?? "unknown")")
    }

    // MARK: - TDF Manifest Builder Tests

    @Test("TDFManifestBuilder: Fetch and wrap key with the KAS's answer")
    func tdfManifestBuilderKASAnswer() async throws {
        let (session, kasURL) = try KASKeyStub.session()
        defer { session.invalidateAndCancel() }
        let builder = TDFManifestBuilder(kasURL: kasURL, urlSession: session)

        // Generate test content key
        let contentKey = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })

        // Build manifest (fetches KAS public key and wraps)
        let manifest = try builder.buildManifest(
            contentKey: contentKey,
            iv: iv,
            policyJSON: FairPlayPolicy.placeholderJSON(),
            publicKey: try await builder.fetchKASPublicKey()
        )

        // Verify manifest structure
        #expect(manifest.encryptionInformation.type == "split")
        #expect(manifest.encryptionInformation.keyAccess.count == 1)

        let keyAccess = manifest.encryptionInformation.keyAccess[0]
        #expect(keyAccess.type == "wrapped")
        #expect(keyAccess.url == kasURL.absoluteString)
        #expect(!keyAccess.wrappedKey.isEmpty, "Wrapped key should not be empty")

        // Verify wrapped key is RSA-2048 size (256 bytes when base64 decoded)
        if let wrappedKeyData = Data(base64Encoded: keyAccess.wrappedKey) {
            #expect(wrappedKeyData.count == 256, "RSA-2048 wrapped key should be 256 bytes")
        }

        print("✅ TDFManifestBuilder works with the KAS's answer")
        print("   Wrapped key size: \(keyAccess.wrappedKey.count) chars (base64)")
    }

    // MARK: - Full Key Exchange Flow

    @Test("E2E: Complete key exchange flow with TDF manifest",
          .enabled(if: FairPlayE2EIntegrationTests.token != nil, "needs ARKAVO_TOKEN: session start requires a passkey token"))
    func completeKeyExchangeFlow() async throws {
        // 1. Generate content key
        let contentKey = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let assetID = "e2e-key-exchange-\(UUID().uuidString)"

        print("=== E2E Key Exchange Test ===")
        print("Asset ID: \(assetID)")
        print("Content Key: \(contentKey.map { String(format: "%02x", $0) }.joined())")

        // 2. Build TDF manifest (wrap key with KAS public key)
        let builder = TDFManifestBuilder(kasURL: serverURL)
        let manifest = try builder.buildManifest(
            contentKey: contentKey,
            iv: iv,
            policyJSON: FairPlayPolicy.placeholderJSON(),
            publicKey: try await builder.fetchKASPublicKey()
        )
        let manifestData = try builder.serializeManifest(manifest)
        let manifestBase64 = manifestData.base64EncodedString()

        print("✅ TDF manifest created")

        // 3. Start FairPlay session
        let sessionURL = serverURL.appendingPathComponent("media/v1/session/start")
        var sessionRequest = URLRequest(url: sessionURL)
        sessionRequest.httpMethod = "POST"
        sessionRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        sessionRequest.setValue("Bearer \(Self.token ?? "")", forHTTPHeaderField: "Authorization")

        let sessionBody: [String: Any] = [
            "userId": "e2e-test-user",
            "assetId": assetID,
            "protocol": "fairplay"
        ]
        sessionRequest.httpBody = try JSONSerialization.data(withJSONObject: sessionBody)

        let (sessionData, sessionResponse) = try await URLSession.shared.data(for: sessionRequest)
        guard let sessionHttp = sessionResponse as? HTTPURLResponse,
              sessionHttp.statusCode == 200 else {
            Issue.record("Failed to start session")
            return
        }

        let sessionJson = try JSONSerialization.jsonObject(with: sessionData) as? [String: Any]
        guard let sessionId = sessionJson?["sessionId"] as? String else {
            Issue.record("No session ID in response")
            return
        }

        print("✅ Session started: \(sessionId)")

        // 4. Request key (simulate key request - without actual SPC we can't complete)
        // Note: Real SPC must come from AVPlayer on device with FairPlay entitlements
        // Here we test the endpoint accepts our request format

        let keyRequestURL = serverURL.appendingPathComponent("media/v1/key-request")
        var keyRequest = URLRequest(url: keyRequestURL)
        keyRequest.httpMethod = "POST"
        keyRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Create a dummy SPC (will fail validation but tests endpoint)
        let dummySPC = Data(repeating: 0x00, count: 64).base64EncodedString()

        let keyBody: [String: Any] = [
            "sessionId": sessionId,
            "userId": "e2e-test-user",
            "assetId": assetID,
            "spcData": dummySPC,
            "tdfManifest": manifestBase64
        ]
        keyRequest.httpBody = try JSONSerialization.data(withJSONObject: keyBody)

        let (keyData, _) = try await URLSession.shared.data(for: keyRequest)

        // We expect this to fail because the SPC is invalid
        // But the error should be about SPC validation, not manifest parsing
        if let errorJson = try? JSONSerialization.jsonObject(with: keyData) as? [String: Any] {
            let errorMsg = errorJson["message"] as? String ?? errorJson["error"] as? String ?? "unknown"
            print("Key request response: \(errorMsg)")

            // Verify the error is about SPC, not TDF manifest
            let lowercaseError = errorMsg.lowercased()
            #expect(!lowercaseError.contains("manifest"), "Error should not be about manifest parsing")
            #expect(!lowercaseError.contains("wrapped"), "Error should not be about key unwrapping")
        }

        print("✅ Key request endpoint accepts TDF manifest format")
        print("   (Expected failure due to dummy SPC)")

        print("=== E2E Key Exchange Test Complete ===")
    }

    // MARK: - Content Structure Tests

    @Test("E2E: Generate complete encrypted fMP4 package")
    func generateEncryptedFMP4Package() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Generate content key and wrap with KAS
        let contentKey = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let keyID = Data(repeating: 0, count: 16)  // All-zero KID per Apple spec
        let assetID = "fmp4-test-\(UUID().uuidString)"

        print("=== Generate Encrypted fMP4 Package ===")
        print("Asset ID: \(assetID)")

        // 2. Build TDF manifest
        let (session, kasURL) = try KASKeyStub.session()
        defer { session.invalidateAndCancel() }
        let builder = TDFManifestBuilder(kasURL: kasURL, urlSession: session)
        let manifest = try builder.buildManifest(
            contentKey: contentKey,
            iv: iv,
            policyJSON: FairPlayPolicy.placeholderJSON(),
            publicKey: try await builder.fetchKASPublicKey()
        )
        let manifestData = try builder.serializeManifest(manifest)
        try manifestData.write(to: tempDir.appendingPathComponent("manifest.json"))
        print("✅ TDF manifest created")

        // 3. Create encrypted fMP4 content
        let track = FMP4Writer.TrackConfig.h264Video(
            width: 1280, height: 720, timescale: 90000,
            sps: [testSPS], pps: [testPPS]
        )

        let encryption = FMP4Writer.EncryptionConfig(keyID: keyID, constantIV: iv)
        let writer = FMP4Writer(tracks: [track], encryption: encryption)

        // Generate init segment
        let initSegment = writer.generateInitSegment()
        try initSegment.write(to: tempDir.appendingPathComponent("init.mp4"))
        print("✅ Init segment: \(initSegment.count) bytes")

        // Generate media segment with synthetic video data
        var samples: [FMP4Writer.Sample] = []
        for i in 0..<90 {  // 3 seconds at 30fps
            let isIDR = (i == 0)
            let sampleData = createVideoSample(isIDR: isIDR, size: isIDR ? 8000 : 2000)
            samples.append(FMP4Writer.Sample(
                data: sampleData,
                duration: 3000,
                isSync: isIDR
            ))
        }

        let segment0 = writer.generateMediaSegment(trackID: 1, samples: samples, baseDecodeTime: 0)
        try segment0.write(to: tempDir.appendingPathComponent("segment0.m4s"))
        print("✅ Segment 0: \(segment0.count) bytes")

        // 4. Generate HLS playlist with FairPlay signaling
        let playlistConfig = FMP4HLSGenerator.PlaylistConfig(
            targetDuration: 4,
            playlistType: .vod,
            initSegmentURI: "init.mp4"
        )

        let fairplayConfig = FMP4HLSGenerator.FairPlayConfig.fairPlay(
            assetID: assetID,
            keyID: keyID,
            iv: iv
        )

        let hlsGenerator = FMP4HLSGenerator(config: playlistConfig, encryption: fairplayConfig)
        let segments = [FMP4HLSGenerator.Segment(uri: "segment0.m4s", duration: 3.0)]
        let playlist = hlsGenerator.generateMediaPlaylist(segments: segments)
        try playlist.write(to: tempDir.appendingPathComponent("playlist.m3u8"), atomically: true, encoding: .utf8)

        print("✅ HLS playlist created")
        print("--- Playlist Content ---")
        print(playlist)
        print("------------------------")

        // 5. Verify package structure
        #expect(playlist.contains("#EXT-X-KEY:METHOD=SAMPLE-AES"))
        #expect(playlist.contains("skd://\(assetID)"))
        #expect(playlist.contains("KEYFORMAT=\"com.apple.streamingkeydelivery\""))
        #expect(playlist.contains("#EXT-X-MAP:URI=\"init.mp4\""))

        // Verify init segment has encryption boxes
        let initData = try Data(contentsOf: tempDir.appendingPathComponent("init.mp4"))
        let hasEncv = initData.range(of: Data([0x65, 0x6E, 0x63, 0x76])) != nil  // "encv"
        let hasSinf = initData.range(of: Data([0x73, 0x69, 0x6E, 0x66])) != nil  // "sinf"
        let hasTenc = initData.range(of: Data([0x74, 0x65, 0x6E, 0x63])) != nil  // "tenc"

        #expect(hasEncv, "Init segment should have encv box")
        #expect(hasSinf, "Init segment should have sinf box")
        #expect(hasTenc, "Init segment should have tenc box")

        // Verify media segment has senc box
        let segmentData = try Data(contentsOf: tempDir.appendingPathComponent("segment0.m4s"))
        let hasSenc = segmentData.range(of: Data([0x73, 0x65, 0x6E, 0x63])) != nil  // "senc"
        let hasSaiz = segmentData.range(of: Data([0x73, 0x61, 0x69, 0x7A])) != nil  // "saiz"
        let hasSaio = segmentData.range(of: Data([0x73, 0x61, 0x69, 0x6F])) != nil  // "saio"

        #expect(hasSenc, "Segment should have senc box")
        #expect(hasSaiz, "Segment should have saiz box")
        #expect(hasSaio, "Segment should have saio box")

        print("✅ All encryption boxes present")
        print("=== Package Generation Complete ===")
    }

    @Test("E2E: Serve encrypted content and verify AVPlayer loads playlist")
    func serveAndLoadEncryptedContent() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Generate encrypted content
        let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let keyID = Data(repeating: 0, count: 16)
        let assetID = "avplayer-test-\(UUID().uuidString)"

        let track = FMP4Writer.TrackConfig.h264Video(
            width: 1280, height: 720, timescale: 90000,
            sps: [testSPS], pps: [testPPS]
        )

        let encryption = FMP4Writer.EncryptionConfig(keyID: keyID, constantIV: iv)
        let writer = FMP4Writer(tracks: [track], encryption: encryption)

        // Generate init and segment
        try writer.generateInitSegment().write(to: tempDir.appendingPathComponent("init.mp4"))

        var samples: [FMP4Writer.Sample] = []
        for i in 0..<90 {
            let isIDR = (i == 0)
            samples.append(FMP4Writer.Sample(
                data: createVideoSample(isIDR: isIDR, size: isIDR ? 8000 : 2000),
                duration: 3000,
                isSync: isIDR
            ))
        }
        try writer.generateMediaSegment(trackID: 1, samples: samples, baseDecodeTime: 0)
            .write(to: tempDir.appendingPathComponent("segment0.m4s"))

        // Generate playlist
        let playlistConfig = FMP4HLSGenerator.PlaylistConfig(
            targetDuration: 4, playlistType: .vod, initSegmentURI: "init.mp4"
        )
        let fairplayConfig = FMP4HLSGenerator.FairPlayConfig.fairPlay(assetID: assetID, keyID: keyID, iv: iv)
        let hlsGenerator = FMP4HLSGenerator(config: playlistConfig, encryption: fairplayConfig)
        let playlist = hlsGenerator.generateMediaPlaylist(segments: [
            FMP4HLSGenerator.Segment(uri: "segment0.m4s", duration: 3.0)
        ])
        try playlist.write(to: tempDir.appendingPathComponent("playlist.m3u8"), atomically: true, encoding: .utf8)

        // Start local server
        let server = LocalHTTPServer(contentDirectory: tempDir)
        let baseURL = try server.start()
        defer { server.stop() }

        print("Serving encrypted content at: \(baseURL)")

        // Track key requests
        let keyTracker = KeyRequestTracker()

        // Load in AVPlayer
        let playlistURL = baseURL.appendingPathComponent("playlist.m3u8")
        let asset = AVURLAsset(url: playlistURL)

        let delegate = KeyRequestCaptureDelegate { keyURI in
            Task { await keyTracker.addRequest(keyURI) }
            print("🔐 Key request triggered: \(keyURI)")
        }
        asset.resourceLoader.setDelegate(delegate, queue: DispatchQueue.main)

        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)

        // Wait for loading
        let startTime = Date()
        while Date().timeIntervalSince(startTime) < 10 {
            if playerItem.status != .unknown {
                break
            }
            if await keyTracker.count > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        // An item loads only while a player holds it, so the player lives through the wait.
        withExtendedLifetime(player) {}

        let keyRequests = await keyTracker.requests
        let status = playerItem.status

        print("Player status: \(status.rawValue)")
        print("Key requests: \(keyRequests)")

        // The important thing is that AVPlayer parsed the manifest and attempted key request
        if !keyRequests.isEmpty {
            #expect(keyRequests.first?.contains(assetID) == true,
                   "Key request should be for our asset")
            print("✅ AVPlayer triggered key request for encrypted content")
        } else {
            print("ℹ️ No key request (FairPlay entitlements may not be available in test environment)")
        }

        // Verify player at least attempted to load (didn't fail on manifest parse)
        if status == .failed {
            let error = playerItem.error?.localizedDescription ?? "unknown"
            // FairPlay key failure is expected without license server
            // But manifest parse or HTTP errors would be bugs
            #expect(!error.lowercased().contains("parse"), "Should not have parse errors")
            #expect(!error.lowercased().contains("404"), "All files should be served")
        }
    }

    // MARK: - Helpers

    func createVideoSample(isIDR: Bool, size: Int = 2000) -> Data {
        var sample = Data()
        let nalType: UInt8 = isIDR ? 0x65 : 0x41
        let payloadSize = size - 4
        let length = UInt32(payloadSize)
        withUnsafeBytes(of: length.bigEndian) { sample.append(contentsOf: $0) }
        sample.append(nalType)
        sample.append(Data(repeating: 0xAB, count: payloadSize - 1))
        return sample
    }
}

// MARK: - The KAS's answer

/// Answers the public key request to one host with an RSA-2048 key generated for it, and any other request with a 404.
private final class KASKeyStub: URLProtocol {
    private static let answers = Mutex<[String: Data]>([:])

    static func session() throws -> (session: URLSession, kasURL: URL) {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        let key = try #require(SecKeyCreateRandomKey(attributes as CFDictionary, nil).flatMap(SecKeyCopyPublicKey))
        let pkcs1 = try #require(SecKeyCopyExternalRepresentation(key, nil) as Data?)
        let spki = Data(rsa2048SPKIHeader) + pkcs1
        let pem = "-----BEGIN PUBLIC KEY-----\n\(spki.base64EncodedString(options: .lineLength64Characters))\n-----END PUBLIC KEY-----\n"
        let host = "\(UUID().uuidString.lowercased()).test"
        let answer = try JSONEncoder().encode(["public_key": pem, "kid": "rsa:2048"])
        answers.withLock { $0[host] = answer }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [KASKeyStub.self]
        return (URLSession(configuration: configuration), try #require(URL(string: "https://\(host)")))
    }

    /// What precedes a PKCS #1 RSA-2048 public key with a 65537 exponent in its SubjectPublicKeyInfo.
    private static let rsa2048SPKIHeader: [UInt8] = [
        0x30, 0x82, 0x01, 0x22, 0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86,
        0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0F, 0x00,
    ]

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host() else { return }
        let isKeyRequest = request.httpMethod == "GET"
            && url.absoluteString == "https://\(host)/kas/v2/kas_public_key?algorithm=rsa:2048"
        let answer = isKeyRequest ? Self.answers.withLock { $0[host] } : nil
        guard let response = HTTPURLResponse(url: url, statusCode: answer == nil ? 404 : 200, httpVersion: "HTTP/1.1",
                                             headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
}

// MARK: - Reuse KeyRequestTracker from LocalHTTPServerPlaybackTests

// Note: KeyRequestTracker and KeyRequestCaptureDelegate are defined in LocalHTTPServerPlaybackTests.swift
// They should be moved to a shared file if needed

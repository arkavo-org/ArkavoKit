import ArkavoCatalog
import Foundation
import XCTest
@testable import ArkavoPublishing

/// No error, value or service of the module prints what it holds, whichever way it is printed.
@MainActor
final class PrivatePrintingTests: XCTestCase {
    private let title = "Private title"
    private let secret = "private-text"

    /// Every way a value ends up as text: interpolated, inside a collection or an optional, reflected, and dumped.
    private func texts(_ value: Any) -> [String] {
        var dumped = ""
        dump(value, to: &dumped)
        var dumpedInside = ""
        dump(["key": value], to: &dumpedInside)
        return ["\(value)", String(describing: value), String(reflecting: value), "\([value])", "\(Optional(value) as Any)",
                "\(["key": value])", dumped, dumpedInside]
    }

    /// `value` prints as `line` alone, and has no part to walk into.
    private func assertPrints(_ line: String, _ value: Any, file: StaticString = #filePath, line at: UInt = #line) {
        XCTAssertEqual("\(value)", line, file: file, line: at)
        XCTAssertEqual(String(reflecting: value), line, file: file, line: at)
        XCTAssertEqual(Mirror(reflecting: value).children.count, 0, "\(line) can be walked into", file: file, line: at)
        for text in texts(value) {
            for held in [title, secret, TestTokens.sub, CatalogFixtures.policyID, CatalogFixtures.hashA] {
                XCTAssertFalse(text.contains(held), "\(line) prints \(held): \(text)", file: file, line: at)
            }
        }
        if let error = value as? any Error {
            // As an app that only has an `NSError` logs it.
            let bridged = error as NSError
            for text in ["\(bridged)", bridged.debugDescription, bridged.localizedDescription, "\(bridged.userInfo)"] {
                XCTAssertFalse(text.contains(title) || text.contains(secret) || text.contains(TestTokens.sub), text,
                               file: file, line: at)
            }
        }
    }

    // MARK: - Errors

    func testErrorsPrintTheirCaseAlone() {
        let refusal = StoredCatalogRefusal(kind: .unverified, sub: TestTokens.sub, pointer: nil, known: KnownCatalog())
        let publishing: [(String, IrohPublishError)] = [
            ("recordingBelongsToAnotherAccount", .recordingBelongsToAnotherAccount(title: title)),
            ("missingManifest", .missingManifest(title: title)),
            ("listedEntryRefused(hasTitle: true)", .listedEntryRefused(title: title)),
            ("recordingLacksCampaign(listed: true)", .recordingLacksCampaign(title: title, listed: true)),
            ("storedCatalogRefused(unverified)", .storedCatalogRefused(refusal)),
            ("storedCatalogOutOfReach(unverifiedAndOutdated)", .storedCatalogOutOfReach(.unverifiedAndOutdated)),
            ("newerArchiveUploaded", .newerArchiveUploaded),
            ("removedSinceUpload", .removedSinceUpload),
            ("notApproved", .notApproved),
            ("ingestUnconfirmed", .ingestUnconfirmed),
        ]
        for (line, error) in publishing { assertPrints(line, error) }
        let catalog: [(String, CatalogTagError)] = [
            ("httpFailure(500)", .httpFailure(500, secret)),
            ("missingManifest", .missingManifest(contentID: secret, title: title)),
            ("storedCatalogOutOfReach(unverified)", .storedCatalogOutOfReach(.unverified)),
            ("notPolicyID", .notPolicyID(contentID: secret)),
            ("policyIDTaken", .policyIDTaken(contentID: secret)),
            ("recordingOwnedByAnotherAccount", .recordingOwnedByAnotherAccount(contentIDs: [secret])),
            ("recordingHasNoOwner", .recordingHasNoOwner(contentIDs: [secret])),
            ("recordingLacksEveryoneAttribute(listed: false)", .recordingLacksEveryoneAttribute(title: title)),
        ]
        for (line, error) in catalog { assertPrints(line, error) }
        assertPrints("unverified", refusal)
        assertPrints("missingEntry", FairPlayArchive.LayoutError.missingEntry(secret))
        assertPrints("unexpectedEntry", FairPlayArchive.LayoutError.unexpectedEntry(secret))
        // What the app threw is for the app: it may say anything.
        assertPrints("CatalogCommitFailure(notApproved)", CatalogCommitFailure(
            publication: CatalogFixtures.publication(secret, title: title), prepared: nil, error: .notApproved,
            account: TestTokens.sub, refusal: CatalogTagError.httpFailure(500, secret)))
    }

    /// What an app has when a save failed, and what it keeps for later.
    func testAFailedCommitPrintsItsErrorAlone() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        await h.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        let outcome = await h.publish(title: title)
        let failure = try XCTUnwrap(outcome.atCommit)
        XCTAssertEqual(failure.publication.title, title)
        assertPrints("CatalogCommitFailure(\(failure.error))", failure)
        assertPrints("UnlistedPublication", failure.unlisted)
        assertPrints("PreparedCatalogUpdate", try XCTUnwrap(failure.prepared))
        assertPrints("list", try XCTUnwrap(failure.prepared).change)
        assertPrints("PublishedEntry", try await h.publisher.commit(try XCTUnwrap(failure.prepared)))
        let live = try await h.publisher.liveCatalog()
        XCTAssertEqual(live.entries.first?.metadata?.title, title)
        assertPrints("LiveCatalog", live)
        assertPrints("CatalogDisplayEntry", try XCTUnwrap(live.entries.first))
        assertPrints("IrohPublisher", h.publisher)
        assertPrints("CatalogTagService", h.catalog)
        assertPrints("PublishedContentStore", h.published)
        assertPrints("CatalogSeqStore", h.seqs)
        assertPrints("CatalogManifestDirectory", h.manifests)
    }

    /// The system's error of a failed request holds the URL, and the account is in the path of the catalog's.
    func testAFailedRequestPrintsNoURL() async throws {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        let uploaded = await h.publish(title: title)
        XCTAssertNotNil(uploaded.entry, "\(uploaded)")
        let kept = UnlistedPublication(CatalogFixtures.publication(CatalogFixtures.policyID), account: TestTokens.sub)
        for code in [URLError.Code.timedOut, .networkConnectionLost, .cannotFindHost] {
            h.wire.before { request in
                let url = try XCTUnwrap(request.url)
                throw URLError(code, userInfo: [NSURLErrorFailingURLErrorKey: url, NSUnderlyingErrorKey: URLError(code, userInfo: [
                    NSURLErrorFailingURLErrorKey: url.appending(path: TestTokens.sub),
                ])])
            }
            let calls: [(name: String, run: () async throws -> Void)] = [
                ("the live catalog", { _ = try await h.publisher.liveCatalog() }),
                ("the stored audience", { _ = try await h.catalog.storedAudience() }),
                ("whether there is one", { _ = try await h.catalog.hasCatalog() }),
                ("a prepare", { _ = try await h.catalog.prepare(.remove(contentID: CatalogFixtures.policyID), beforeSigning: { _ in }) }),
                ("emptying", { _ = try await h.catalog.removeAll() }),
                ("a removal", { try await h.publisher.remove(contentID: CatalogFixtures.policyID) }),
                ("the end of the account", { _ = try await h.publisher.clearCatalog(of: TestTokens.sub) }),
                ("a listing", { try await h.publisher.list(kept) }),
                ("another upload", { _ = try await h.uploadAgain(CatalogFixtures.publication("rec-a"), prepared: nil) }),
                ("a publish", {
                    _ = try await h.publisher.publish(archive: PublisherHarness.archive, recordingFileName: "Other.mov",
                                                      title: self.title, fallbackTitle: self.title,
                                                      requiredStoredAudience: nil, requiredNewAudience: nil)
                }),
            ]
            for (name, run) in calls {
                do {
                    try await run()
                    XCTFail("\(name): expected a failure")
                } catch {
                    for text in texts(error) + texts(error as NSError) + ["\((error as NSError).userInfo)"] {
                        XCTAssertFalse(text.contains(TestTokens.sub) || text.contains("http"), "\(name): \(text)")
                    }
                    if let failure = error as? URLError { XCTAssertEqual(failure, URLError(code), name) }
                    XCTAssertEqual(IrohPublishError(catalogError: error), .serviceUnreachable, name)
                }
            }
        }
    }

    // MARK: - Values

    func testValuesPrintTheirTypeAlone() throws {
        let hash = CatalogFixtures.hashA
        let manifest = CatalogFixtures.recordingManifest
        let publication = CatalogFixtures.publication(secret, hash: hash, title: title)
        let checked = SensitiveContentFindings(isSensitive: true, detected: [.sexuallyExplicit])
        let answer = PublishingTransport.Answer(
            response: HTTPURLResponse(url: URL(string: "https://example.com/\(secret)")!, statusCode: 200, httpVersion: nil,
                                      headerFields: ["X-Private": secret])!,
            body: AsyncThrowingStream { $0.finish() })
        let values: [(String, Any)] = [
            ("CatalogPublication", publication),
            ("RecordingTitle", try XCTUnwrap(RecordingTitle(secret))),
            ("CatalogListingResult", CatalogListingResult(contentID: secret, replaced: [secret])),
            ("CatalogManifestRequest", CatalogManifestRequest(contentID: secret, payloadHash: hash, payloadSize: 1)),
            ("RecordingManifest", RecordingManifest(json: manifest, proof: .kept)),
            ("RecordingPolicy", try RecordingPolicy(manifestJSON: manifest, scheme: .shipped)),
            ("CatalogTDFPolicy", CatalogTDFPolicy(body: Data(secret.utf8), kasURL: secret)),
            ("ContentDeclaration", ContentDeclaration(nudity: true, violence: false)),
            ("SensitiveContentFindings", checked),
            ("ContentMarking", ContentMarking(policyMembers: [secret: secret], attributeFQNs: [secret])),
            ("CatalogAssertion", CatalogSigningFixtures.assertion(challenge: Data(secret.utf8), userID: Data(secret.utf8))),
            ("DeviceTokenClaims", DeviceTokenClaims(token: TestTokens.token(sub: TestTokens.sub))),
            ("IrohNodeAddress", IrohNodeAddress(endpointId: secret, relayUrl: secret, directAddresses: [secret])),
            ("Answer", answer),
        ]
        for (line, value) in values { assertPrints(line, value) }
    }

    func testChoicesPrintTheirCaseAlone() throws {
        let values: [(String, Any)] = [
            ("everyone", CatalogAudience.everyone(attribute: secret)),
            ("campaign", CatalogAudience.campaign(id: secret)),
            ("campaign", StoredCatalogAudience.sealed(.campaign(id: secret))),
            ("noCatalog", StoredCatalogAudience.noCatalog),
            ("campaign", PatreonCampaignState.campaign(secret)),
            ("noCampaign", PatreonCampaignState.noCampaign),
            ("unknown", PatreonCampaignState.unknown),
            ("value", StoredSession.value(secret)),
            ("none", StoredSession.none),
            ("unreadable", StoredSession.unreadable),
            ("remove", CatalogChange.remove(contentID: secret)),
            ("rename", CatalogChange.rename(contentID: secret, title: try XCTUnwrap(RecordingTitle(secret)))),
            ("removeAll", CatalogChange.removeAll),
            ("setProfile", CatalogChange.setProfile(AccountProfile(description: secret), basedOn: .absent)),
            ("publish", CatalogPublishGate.Change.publish(contentID: secret, replacing: [secret], archiveIsPostQuantum: true)),
            ("hide", CatalogPublishGate.Change.hide),
            ("removeAll", CatalogPublishGate.Change.removeAll),
        ]
        for (line, value) in values { assertPrints(line, value) }
    }

    /// What was found and said of a recording stays out of a log too: `recordLine(recordingID:)` is for the app's own record.
    func testAnAnalysisPrintsNothingItFound() async throws {
        let analysis = try await SafetyFilter.analyze(
            videoAt: GoldenMovies.plain, analyzer: StubSensitiveContentAnalyzer(
                findings: .success(SensitiveContentFindings(isSensitive: true, detected: [.sexuallyExplicit, .goreOrViolence]))))
        XCTAssertEqual(analysis.found, [.nudity, .violence])
        let tagging = SafetyFilter.finalize(analysis, tags: ContentDeclaration(nudity: true, violence: false))
        assertPrints("SafetyAnalysis", analysis)
        assertPrints("SafetyTagging", tagging)
        assertPrints("tagged", SafetyFilterOutcome.tagged(tagging))
        let found = try await SafetyFilter.classify(videoAt: GoldenMovies.plain,
                                                    declaration: ContentDeclaration(nudity: true, violence: true),
                                                    analyzer: Quiet())
        XCTAssertEqual(found.flagged, [.nudity, .violence])
        for value in [found, SafetyFilterOutcome.passed(found), analysis, tagging, SafetyFilterOutcome.tagged(tagging)] as [Any] {
            for text in texts(value) { XCTAssertFalse(text.contains("nudity") || text.contains("violence"), text) }
        }
        assertPrints("SafetyClassification", found)
        assertPrints("passed", SafetyFilterOutcome.passed(found))
        assertPrints("refused(readFailed)", SafetyFilterOutcome.refused(.readFailed))
    }

    // MARK: - Services

    func testStoresAndProvidersPrintTheirTypeAlone() async throws {
        let storage = UserDefaultsStorage(ThrowawayDefaults.make(for: self))
        let permission = EveryoneAudiencePermission { _ in .permitted }
        _ = await permission.answer(sub: TestTokens.sub, keepsDenial: true)
        let keys = DeviceKeyStore.keychain(service: secret, accessGroup: secret)
        let values: [(String, Any)] = [
            ("UserDefaultsStorage", storage),
            ("EveryoneAudiencePermission", permission),
            ("CatalogAudienceChoice", CatalogAudienceChoice(storage: storage, key: secret, permission: permission)),
            ("DeviceKeyStore", keys),
            ("DeviceTokenProvider", DeviceTokenProvider(
                identityURL: TestServices.identity, transport: PublishingTransport { _ in throw URLError(.notConnectedToInternet) },
                attester: NoAttester(),
                handle: { _ in nil }, keys: keys, storage: storage, storageKeyPrefix: secret)),
        ]
        for (line, value) in values { assertPrints(line, value) }
    }
}

/// Finds nothing.
private struct Quiet: SensitiveContentAnalyzing {
    let isAnalysisEnabled = true
    func analyzeVideo(at _: URL, progress _: @escaping @Sendable (Double) -> Void) async throws -> SensitiveContentFindings {
        SensitiveContentFindings(isSensitive: false, detected: [])
    }
}

/// A device without App Attest.
private struct NoAttester: DeviceAttesting {
    let isSupported = false
    func generateKey() async throws -> String { throw CancellationError() }
    func attestKey(_: String, clientDataHash _: Data) async throws -> Data { throw CancellationError() }
    func generateAssertion(_: String, clientDataHash _: Data) async throws -> Data { throw CancellationError() }
}

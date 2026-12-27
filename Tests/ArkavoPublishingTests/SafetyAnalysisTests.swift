@testable import ArkavoPublishing
import XCTest

/// The two steps: the system's analysis for the creator to see, then the creator's answers, which are the recording's tags.
final class SafetyAnalysisTests: XCTestCase {
    private let video = GoldenMovies.plain
    private let allTags = [
        ContentDeclaration(nudity: false, violence: false), ContentDeclaration(nudity: true, violence: false),
        ContentDeclaration(nudity: false, violence: true), ContentDeclaration(nudity: true, violence: true),
    ]

    private func analyzer(_ detected: Set<SensitiveContentFindings.Detected>, sensitive: Bool? = nil) -> StubSensitiveContentAnalyzer {
        StubSensitiveContentAnalyzer(
            findings: .success(SensitiveContentFindings(isSensitive: sensitive ?? !detected.isEmpty, detected: detected)))
    }

    // MARK: - The analysis

    /// What the one step refuses, sensitive content without a name, is told here.
    func testTheAnalysisHandsOverWhatWasFound() async throws {
        let cases: [(Set<SensitiveContentFindings.Detected>, Bool, Set<SensitiveContentType>, Bool)] = [
            ([], false, [], false),
            ([.sexuallyExplicit], true, [.nudity], false),
            ([.goreOrViolence], true, [.violence], false),
            ([.sexuallyExplicit, .goreOrViolence], true, [.nudity, .violence], false),
            ([.sexuallyExplicit], false, [.nudity], false),
            ([], true, [], true),
            ([.unrecognized], true, [], true),
            ([.unrecognized], false, [], true),
            ([.sexuallyExplicit, .unrecognized], true, [.nudity], true),
        ]
        let digest = try XCTUnwrap(try GoldenMovies.digests()["plain.mov"])
        for (detected, sensitive, found, unnamed) in cases {
            let what = "\(detected), sensitive \(sensitive)"
            let system = analyzer(detected, sensitive: sensitive)
            let analysis = try await SafetyFilter.analyze(videoAt: video, analyzer: system)
            XCTAssertEqual(analysis.found, found, what)
            XCTAssertEqual(analysis.foundUnnamed, unnamed, what)
            XCTAssertEqual(analysis.videoDigest.map { String(format: "%02x", $0) }.joined(), digest)
            do {
                let one = try await SafetyFilter.classify(videoAt: video, declaration: allTags[0], analyzer: system)
                XCTAssertEqual(one.detected, found, what)
                XCTAssertFalse(unnamed, what)
            } catch {
                XCTAssertEqual(error as? SafetyFilterError, .unlabeledSensitiveContent, what)
                XCTAssertTrue(unnamed, what)
            }
        }
    }

    /// Nothing of it outlives the app's run: it can't be encoded, and only an analysis makes one.
    func testAnAnalysisCantBeStored() async throws {
        let analysis = try await SafetyFilter.analyze(videoAt: video, analyzer: analyzer([]))
        for value in [analysis, SafetyFilter.finalize(analysis, tags: allTags[0])] as [Any] {
            XCTAssertFalse(value is any Encodable)
            XCTAssertFalse(value is any Decodable)
            XCTAssertFalse(value is NSCoding)
        }
    }

    func testThereIsNoAnalysisWithoutOneThatFinished() async throws {
        let off = StubSensitiveContentAnalyzer(enabled: false, findings: .success(SensitiveContentFindings(isSensitive: false, detected: [])))
        let failing = StubSensitiveContentAnalyzer(findings: .failure(.init()))
        let folder = GoldenMovies.plain.deletingLastPathComponent()
        let locked = try GoldenMovies.copy("plain.mov", for: self)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        for (analyzer, url, expected) in [(off, video, SafetyFilterError.analysisOff), (failing, video, .analysisFailed),
                                          (analyzer([]), GoldenMovies.url("hevc.mov"), .unreadableVideo),
                                          (analyzer([]), folder.appendingPathComponent("missing.mov"), .unreadableVideo),
                                          (analyzer([]), locked, .readFailed)] {
            do {
                _ = try await SafetyFilter.analyze(videoAt: url, analyzer: analyzer)
                XCTFail("analyzed")
            } catch {
                XCTAssertEqual(error as? SafetyFilterError, expected)
            }
        }
        XCTAssertEqual(off.analyzeCalls, 0)

        let (video, quiet) = (video, analyzer([]))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SafetyFilter.analyze(videoAt: video, analyzer: quiet)
        }
        do {
            _ = try await cancelled.value
            XCTFail("analyzed")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    func testAFileThatChangesDuringTheAnalysisGivesNone() async throws {
        let url = try GoldenMovies.copy("plain.mov", for: self)
        let changing = StubSensitiveContentAnalyzer(
            findings: .success(SensitiveContentFindings(isSensitive: false, detected: [])),
            whileAnalyzing: { url in
                do { try Self.append(to: url) } catch { XCTFail("\(error)") }
            })
        do {
            _ = try await SafetyFilter.analyze(videoAt: url, analyzer: changing)
            XCTFail("analyzed")
        } catch {
            XCTAssertEqual(error as? SafetyFilterError, .videoChanged)
        }
    }

    // MARK: - The tags

    /// Every set of tags after every set of findings: the tags are the creator's alone, and what was found stays beside them.
    func testTheCreatorsAnswersAreTheTags() async throws {
        let official = try XCTUnwrap(CatalogAudience.creatorAttribute(subject: TestTokens.sub))
        for bits in 0 ..< 8 {
            var detected: Set<SensitiveContentFindings.Detected> = []
            if bits & 1 != 0 { detected.insert(.sexuallyExplicit) }
            if bits & 2 != 0 { detected.insert(.goreOrViolence) }
            if bits & 4 != 0 { detected.insert(.unrecognized) }
            let analysis = try await SafetyFilter.analyze(videoAt: video, analyzer: analyzer(detected))
            for answers in allTags {
                let what = "found \(detected), answered \(answers.declaredTypes)"
                let tagging = SafetyFilter.finalize(analysis, tags: answers)
                XCTAssertEqual(tagging.tags, answers.declaredTypes, what)
                XCTAssertEqual(tagging.found, analysis.found, what)
                XCTAssertEqual(tagging.foundUnnamed, bits & 4 != 0, what)
                XCTAssertEqual(tagging.videoDigest, analysis.videoDigest, what)
                var difference: Set<SensitiveContentType> = []
                if bits & 1 != 0, !answers.nudity { difference.insert(.nudity) }
                if bits & 2 != 0, !answers.violence { difference.insert(.violence) }
                XCTAssertEqual(tagging.foundButNotTagged, difference, what)
                // What was found without a type counts too, until something is tagged.
                XCTAssertEqual(tagging.overruled,
                               !difference.isEmpty || (bits & 4 != 0 && !answers.nudity && !answers.violence), what)

                // The policy says the tags as categories, and nothing of what was found: no "passed" in any of them.
                let json = try TDFPolicyBuilder.policyJSON(attributeFQNs: [official], tagging: tagging)
                let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
                XCTAssertEqual(Set(policy.keys), ["body", "uuid"], what)
                let body = try XCTUnwrap(policy["body"] as? [String: Any])
                XCTAssertEqual(Set(body.keys), ["dataAttributes", "dissem"], what)
                XCTAssertEqual((body["dataAttributes"] as? [[String: String]])?.map { $0["attribute"] },
                               [official] + ContentMarking.contentCategories(of: answers.declaredTypes).attributeFQNs, what)
                let text = String(decoding: json, as: UTF8.self)
                for word in [SafetyClassification.policyKey, "classification", "filter", "passed", "flagged"] {
                    XCTAssertFalse(text.contains(word), "\(what): \(word)")
                }
            }
        }
    }

    /// An earlier archive's audience can carry its categories: they are not this recording's.
    func testAnEarlierArchivesCategoriesAreDropped() async throws {
        let tagging = SafetyFilter.finalize(try await SafetyFilter.analyze(videoAt: video, analyzer: analyzer([.sexuallyExplicit])),
                                            tags: allTags[0])
        let earlier = ContentMarking.contentCategories(of: [.nudity, .violence]).attributeFQNs
        let campaign = "https://patreon.arkavo.com/attr/campaign/value/12345"
        let text = String(decoding: try TDFPolicyBuilder.policyJSON(attributeFQNs: [earlier[0], campaign, earlier[1]], tagging: tagging),
                          as: UTF8.self)
        XCTAssertTrue(text.contains(#"[{"attribute":"\#(campaign)"},{"attribute":"\#(ContentMarking.contentCategoryPrefix)none"}]"#), text)
        XCTAssertThrowsError(try TDFPolicyBuilder.policyJSON(attributeFQNs: earlier, tagging: tagging)) {
            XCTAssertEqual($0 as? FairPlayProtectionError, .noTier)
        }
    }

    /// The creator takes their time, and can change an answer. The file isn't looked at again: the digest is what the
    /// recording is protected with, and a changed video has another.
    func testTheDigestHoldsTheRecordingToTheAnalysis() async throws {
        let url = try GoldenMovies.copy("plain.mov", for: self)
        let analysis = try await SafetyFilter.analyze(videoAt: url, analyzer: analyzer([]))
        XCTAssertEqual(SafetyFilter.finalize(analysis, tags: allTags[1]).tags, [.nudity])
        try FileManager.default.removeItem(at: url)
        try FileManager.default.copyItem(at: GoldenMovies.url("turned.mov"), to: url)
        let tagging = SafetyFilter.finalize(analysis, tags: allTags[0])
        XCTAssertEqual(tagging.tags, [])
        XCTAssertEqual(tagging.videoDigest, analysis.videoDigest)
        let now = try await SafetyFilter.analyze(videoAt: url, analyzer: analyzer([])).videoDigest
        XCTAssertNotEqual(tagging.videoDigest, now)
    }

    func testTheRecordLineSaysWhatWasFoundAndWhatWasTagged() async throws {
        let id = try XCTUnwrap(UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
        let line = { (detected: Set<SensitiveContentFindings.Detected>, tags: ContentDeclaration) async throws in
            let analysis = try await SafetyFilter.analyze(videoAt: self.video, analyzer: self.analyzer(detected))
            return SafetyFilterOutcome.tagged(SafetyFilter.finalize(analysis, tags: tags)).recordLine(recordingID: id)
        }
        let start = "recording 11111111-2222-4333-8444-555555555555: "
        let both = try await line([.sexuallyExplicit, .unrecognized], allTags[2])
        XCTAssertEqual(both, start + "tagged [violence]; found [nudity] and something unnamed; found but not tagged [nudity]")
        let same = try await line([.sexuallyExplicit, .goreOrViolence], allTags[3])
        XCTAssertEqual(same, start + "tagged [nudity, violence]; found [nudity, violence]; found but not tagged []")
    }

    private static func append(to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
    }
}

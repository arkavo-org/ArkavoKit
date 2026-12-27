@testable import ArkavoPublishing
import SensitiveContentAnalysis
import Synchronization
import XCTest

/// Stands in for on-device Sensitive Content Analysis.
final class StubSensitiveContentAnalyzer: SensitiveContentAnalyzing {
    struct Failure: Error {}

    let isAnalysisEnabled: Bool
    private let findings: Result<SensitiveContentFindings, Failure>
    private let progress: [Double]
    /// Runs in each analysis, with the file it was given.
    private let whileAnalyzing: @Sendable (URL) -> Void
    private let calls = Mutex(0)

    init(enabled: Bool = true, progress: [Double] = [], findings: Result<SensitiveContentFindings, Failure>,
         whileAnalyzing: @escaping @Sendable (URL) -> Void = { _ in }) {
        isAnalysisEnabled = enabled
        self.progress = progress
        self.findings = findings
        self.whileAnalyzing = whileAnalyzing
    }

    var analyzeCalls: Int { calls.withLock { $0 } }

    func analyzeVideo(at url: URL, progress report: @escaping @Sendable (Double) -> Void) async throws -> SensitiveContentFindings {
        calls.withLock { $0 += 1 }
        whileAnalyzing(url)
        for fraction in progress { report(fraction) }
        return try findings.get()
    }
}

/// The check before a recording is protected, with a stub analyzer and a small movie: no entitlement.
final class SafetyFilterTests: XCTestCase {
    private let none = ContentDeclaration(nudity: false, violence: false)
    private let video = GoldenMovies.plain

    private func clean() -> StubSensitiveContentAnalyzer {
        StubSensitiveContentAnalyzer(findings: .success(SensitiveContentFindings(isSensitive: false, detected: [])))
    }

    private func assertRefuses(
        _ analyzer: StubSensitiveContentAnalyzer, with expected: SafetyFilterError,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await SafetyFilter.classify(videoAt: video, declaration: none, analyzer: analyzer)
            XCTFail("the filter passed", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? SafetyFilterError, expected, file: file, line: line)
        }
    }

    func testAnalysisOffRefusesWithoutAnalyzing() async {
        let analyzer = StubSensitiveContentAnalyzer(
            enabled: false, findings: .success(SensitiveContentFindings(isSensitive: false, detected: [])))
        await assertRefuses(analyzer, with: .analysisOff)
        XCTAssertEqual(analyzer.analyzeCalls, 0)
    }

    // MARK: - The file

    func testTheClassificationCarriesTheDigestOfTheCheckedFile() async throws {
        for (name, expected) in try GoldenMovies.digests() {
            let passed = try await SafetyFilter.classify(videoAt: GoldenMovies.url(name), declaration: none, analyzer: clean())
            XCTAssertEqual(passed.videoDigest.map { String(format: "%02x", $0) }.joined(), expected, name)
        }
    }

    func testAFileThatCannotBeProtectedIsRefusedWithoutAnalyzing() async {
        // The fourth is no movie, and the last isn't there.
        for url in [GoldenMovies.url("two-tracks.mov"), GoldenMovies.url("hevc.mov"), URL(filePath: "/dev/null"),
                    GoldenMovies.url("digests.json"), GoldenMovies.url("none.mov")] {
            let analyzer = clean()
            do {
                _ = try await SafetyFilter.classify(videoAt: url, declaration: none, analyzer: analyzer)
                XCTFail("\(url.lastPathComponent) passed")
            } catch {
                XCTAssertEqual(error as? SafetyFilterError, .unreadableVideo, url.lastPathComponent)
            }
            XCTAssertEqual(analyzer.analyzeCalls, 0, url.lastPathComponent)
        }
    }

    /// The file is there and is fine, and this process can't read it now, or not even look at it: what a try after that
    /// changes is said apart from a file that can't be protected.
    func testAReadThatFailsIsRefusedAndAnotherTryCanSucceed() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "locked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let url = directory.appending(path: "plain.mov")
        try FileManager.default.copyItem(at: GoldenMovies.plain, to: url)
        let modes: @Sendable (Int, Int) throws -> Void = { ofDirectory, ofFile in
            // The file can be reached only while the directory is open.
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try FileManager.default.setAttributes([.posixPermissions: ofFile], ofItemAtPath: url.path)
            try FileManager.default.setAttributes([.posixPermissions: ofDirectory], ofItemAtPath: directory.path)
        }
        addTeardownBlock {
            try modes(0o700, 0o600)
            try FileManager.default.removeItem(at: directory)
        }
        for (reason, ofDirectory, ofFile) in [("the file", 0o700, 0), ("its directory", 0, 0o600)] {
            try modes(ofDirectory, ofFile)
            let analyzer = clean()
            do {
                _ = try await SafetyFilter.classify(videoAt: url, declaration: none, analyzer: analyzer)
                XCTFail("\(reason): passed")
            } catch {
                XCTAssertEqual(error as? SafetyFilterError, .readFailed, reason)
            }
            XCTAssertEqual(analyzer.analyzeCalls, 0, reason)
        }

        try modes(0o700, 0o600)
        let passed = try await SafetyFilter.classify(videoAt: url, declaration: none, analyzer: clean())
        XCTAssertEqual(passed.videoDigest.map { String(format: "%02x", $0) }.joined(), try GoldenMovies.digests()["plain.mov"])
    }

    func testAFileThatChangesDuringTheAnalysisIsRefused() async throws {
        let changes: [(String, @Sendable (URL) throws -> Void)] = [
            ("another file in its place", { url in
                try FileManager.default.removeItem(at: url)
                try FileManager.default.copyItem(at: GoldenMovies.url("turned.mov"), to: url)
            }),
            ("written to", { url in
                let handle = try FileHandle(forWritingTo: url)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([0]))
                try handle.close()
            }),
            ("written over in place, its modification time as before", { url in
                var before = stat()
                XCTAssertEqual(stat(url.path, &before), 0)
                let handle = try FileHandle(forUpdating: url)
                try handle.seek(toOffset: try handle.seekToEnd() / 2)
                try handle.write(contentsOf: Data(repeating: 0xA5, count: 64))
                try handle.close()
                // To the nanosecond, which a `Date` can't hold.
                XCTAssertEqual(utimensat(AT_FDCWD, url.path, [before.st_atimespec, before.st_mtimespec], 0), 0)
                var after = stat()
                XCTAssertEqual(stat(url.path, &after), 0)
                XCTAssertEqual(after.st_size, before.st_size)
                XCTAssertEqual(after.st_ino, before.st_ino)
                XCTAssertEqual(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
                XCTAssertEqual(after.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec)
            }),
            ("removed", { url in try FileManager.default.removeItem(at: url) }),
        ]
        for (reason, change) in changes {
            let url = try GoldenMovies.copy("plain.mov", for: self)
            let analyzer = StubSensitiveContentAnalyzer(
                findings: .success(SensitiveContentFindings(isSensitive: false, detected: [])),
                whileAnalyzing: { url in
                    do { try change(url) } catch { XCTFail("\(reason): \(error)") }
                })
            do {
                _ = try await SafetyFilter.classify(videoAt: url, declaration: none, analyzer: analyzer)
                XCTFail("\(reason): passed")
            } catch {
                XCTAssertEqual(error as? SafetyFilterError, reason == "removed" ? .unreadableVideo : .videoChanged, reason)
            }
        }
    }

    // MARK: - The analysis

    func testAnalysisErrorRefuses() async {
        await assertRefuses(StubSensitiveContentAnalyzer(findings: .failure(.init())), with: .analysisFailed)
    }

    func testSensitiveContentItCannotLabelRefuses() async {
        await assertRefuses(
            StubSensitiveContentAnalyzer(findings: .success(SensitiveContentFindings(isSensitive: true, detected: []))),
            with: .unlabeledSensitiveContent)
        await assertRefuses(
            StubSensitiveContentAnalyzer(findings: .success(
                SensitiveContentFindings(isSensitive: true, detected: [.sexuallyExplicit, .unrecognized]))),
            with: .unlabeledSensitiveContent)
        await assertRefuses(
            StubSensitiveContentAnalyzer(findings: .success(SensitiveContentFindings(isSensitive: false, detected: [.unrecognized]))),
            with: .unlabeledSensitiveContent)
    }

    func testDetectedTypesMapOneToOne() async throws {
        let cases: [(Set<SensitiveContentFindings.Detected>, Set<SensitiveContentType>)] = [
            ([], []),
            ([.sexuallyExplicit], [.nudity]),
            ([.goreOrViolence], [.violence]),
            ([.sexuallyExplicit, .goreOrViolence], [.nudity, .violence]),
        ]
        for (detected, expected) in cases {
            let analyzer = StubSensitiveContentAnalyzer(
                findings: .success(SensitiveContentFindings(isSensitive: !detected.isEmpty, detected: detected)))
            let result = try await SafetyFilter.classify(videoAt: video, declaration: none, analyzer: analyzer)
            XCTAssertEqual(result.detected, expected)
            XCTAssertEqual(result.declared, [])
            XCTAssertEqual(result.flagged, expected)
            XCTAssertEqual(analyzer.analyzeCalls, 1)
        }
    }

    func testFlaggedIsTheDeclaredPlusTheDetected() async throws {
        let declaredOnly = try await SafetyFilter.classify(
            videoAt: video, declaration: ContentDeclaration(nudity: true, violence: true), analyzer: clean())
        XCTAssertEqual(declaredOnly.flagged, [.nudity, .violence])
        XCTAssertEqual(declaredOnly.declared, [.nudity, .violence])
        XCTAssertEqual(declaredOnly.detected, [])

        let detectedDespiteNo = try await SafetyFilter.classify(
            videoAt: video, declaration: ContentDeclaration(nudity: false, violence: true),
            analyzer: StubSensitiveContentAnalyzer(
                findings: .success(SensitiveContentFindings(isSensitive: true, detected: [.sexuallyExplicit]))))
        XCTAssertEqual(detectedDespiteNo.flagged, [.nudity, .violence])
        XCTAssertEqual(detectedDespiteNo.flaggedInOrder, [.nudity, .violence])
    }

    func testSystemContentTypesMapToFindings() throws {
        guard #available(iOS 27, macOS 27, *) else { throw XCTSkip("the system names what it found from iOS 27 and macOS 27") }
        XCTAssertEqual(
            SystemSensitiveContentAnalyzer.findings(isSensitive: false, detectedTypes: []),
            SensitiveContentFindings(isSensitive: false, detected: []))
        XCTAssertEqual(
            SystemSensitiveContentAnalyzer.findings(isSensitive: true, detectedTypes: [.sexuallyExplicit, .goreOrViolence]),
            SensitiveContentFindings(isSensitive: true, detected: [.sexuallyExplicit, .goreOrViolence]))
        XCTAssertEqual(
            SystemSensitiveContentAnalyzer.findings(
                isSensitive: true, detectedTypes: [SCSensitivityAnalysis.ContentType(rawValue: "SomeFutureType")]),
            SensitiveContentFindings(isSensitive: true, detected: [.unrecognized]))
    }

    func testRecordLines() async throws {
        let id = try XCTUnwrap(UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
        let passed = try await SafetyFilter.classify(
            videoAt: video, declaration: ContentDeclaration(nudity: true, violence: false),
            analyzer: StubSensitiveContentAnalyzer(
                findings: .success(SensitiveContentFindings(isSensitive: true, detected: [.goreOrViolence]))))
        XCTAssertEqual(SafetyFilterOutcome.passed(passed).recordLine(recordingID: id),
                       "recording 11111111-2222-4333-8444-555555555555: passed; flagged [nudity, violence]; declared [nudity]; detected [violence]")
        let cleanResult = try await SafetyFilter.classify(videoAt: video, declaration: none, analyzer: clean())
        XCTAssertEqual(SafetyFilterOutcome.passed(cleanResult).recordLine(recordingID: id),
                       "recording 11111111-2222-4333-8444-555555555555: passed; flagged []; declared []; detected []")
        XCTAssertEqual(SafetyFilterOutcome.refused(.analysisOff).recordLine(recordingID: id),
                       "recording 11111111-2222-4333-8444-555555555555: refused (analysis-off)")
        XCTAssertEqual(SafetyFilterOutcome.refused(.analysisFailed).recordLine(recordingID: id),
                       "recording 11111111-2222-4333-8444-555555555555: refused (analysis-failed)")
        XCTAssertEqual(SafetyFilterOutcome.refused(.unlabeledSensitiveContent).recordLine(recordingID: id),
                       "recording 11111111-2222-4333-8444-555555555555: refused (unlabeled-sensitive-content)")
        XCTAssertEqual(SafetyFilterOutcome.refused(.unreadableVideo).recordLine(recordingID: id),
                       "recording 11111111-2222-4333-8444-555555555555: refused (unreadable-video)")
        XCTAssertEqual(SafetyFilterOutcome.refused(.readFailed).recordLine(recordingID: id),
                       "recording 11111111-2222-4333-8444-555555555555: refused (read-failed)")
        XCTAssertEqual(SafetyFilterOutcome.refused(.videoChanged).recordLine(recordingID: id),
                       "recording 11111111-2222-4333-8444-555555555555: refused (video-changed)")
    }

    func testProgressIsTheAnalyzers() async throws {
        let seen = Mutex([Double]())
        _ = try await SafetyFilter.classify(
            videoAt: video, declaration: none,
            analyzer: StubSensitiveContentAnalyzer(
                progress: [0.25, 1], findings: .success(SensitiveContentFindings(isSensitive: false, detected: []))),
            progress: { fraction in seen.withLock { $0.append(fraction) } })
        XCTAssertEqual(seen.withLock { $0 }, [0.25, 1])
    }

    /// A check stopped by the person is no failed check.
    func testACancelledCheckThrowsCancellationWhateverTheAnalyzerThrew() async {
        let (video, none) = (video, none)
        let check = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SafetyFilter.classify(videoAt: video, declaration: none,
                                                   analyzer: StubSensitiveContentAnalyzer(findings: .failure(.init())))
        }
        let result = await check.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }
}

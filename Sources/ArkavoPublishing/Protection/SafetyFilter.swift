import Foundation

// What a recording shows, settled before it is protected: the system's on-device analysis and what the creator says. It
// runs where the plaintext is: the service holds only ciphertext, and a viewer decrypts only inside the player. The result
// goes into the protected copy's policy.
//
// Two ways to it, with a result of its own each. `SafetyFilter.classify` takes the creator's answers first and adds what the
// system found: a `SafetyClassification`. `SafetyFilter.analyze` gives what was found to the app, which shows it to the
// creator, and `SafetyFilter.finalize` takes the creator's answers then: a `SafetyTagging`.

/// The bound classification's vocabulary, in the order it is written.
public enum SensitiveContentType: String, CaseIterable, Sendable {
    case nudity
    case violence
}

/// The creator's two answers. There is no unanswered state: an app builds one only when both questions are answered.
public struct ContentDeclaration: Equatable, Sendable {
    public var nudity: Bool
    public var violence: Bool

    public init(nudity: Bool, violence: Bool) {
        self.nudity = nudity
        self.violence = violence
    }

    public var declaredTypes: Set<SensitiveContentType> {
        var types: Set<SensitiveContentType> = []
        if nudity { types.insert(.nudity) }
        if violence { types.insert(.violence) }
        return types
    }
}

/// What on-device analysis reported for a recording, as the analyzer has it.
public struct SensitiveContentFindings: Equatable, Sendable {
    public enum Detected: Hashable, Sendable {
        /// `SCSensitivityAnalysis.ContentType.sexuallyExplicit`
        case sexuallyExplicit
        /// `SCSensitivityAnalysis.ContentType.goreOrViolence`
        case goreOrViolence
        /// Any other type a later SDK reports.
        case unrecognized
    }

    public var isSensitive: Bool
    public var detected: Set<Detected>

    public init(isSensitive: Bool, detected: Set<Detected>) {
        self.isSensitive = isSensitive
        self.detected = detected
    }
}

/// On-device content analysis of a recording file. The system's is `SystemSensitiveContentAnalyzer`.
public protocol SensitiveContentAnalyzing: Sendable {
    /// False when analysis cannot run on this device.
    var isAnalysisEnabled: Bool { get }
    /// - Parameter progress: May be called with a fraction from 0 to 1, on any thread. An analyzer can report the start and
    ///   the end alone, or nothing, so an app shows that the analysis runs, not how far it is.
    func analyzeVideo(at url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> SensitiveContentFindings
}

/// The result of the one step, `SafetyFilter.classify`: an analysis that finished, and what the creator declared. It goes
/// into the bound policy. Only `classify` creates one (the initializer is file-private), so no policy says "passed" for an
/// analysis that did not run, and `videoDigest` is always that of the analyzed file.
public struct SafetyClassification: Equatable, Sendable {
    public static let policyKey = "arkavo:classification"
    public static let version = 1

    /// Types the creator declared.
    public let declared: Set<SensitiveContentType>
    /// Types the analysis detected.
    public let detected: Set<SensitiveContentType>
    /// The digest of the analyzed file's video, 32 bytes: the `expectedVideoDigest` to protect the recording with
    /// (ArkavoMediaKit 0.9.0 and later), which refuses any other video. **This is what binds the result to the recording.**
    /// `SafetyFilterError.videoChanged` only finds early a file that changed while it was analyzed; protect with the digest
    /// whatever became of the file since.
    public let videoDigest: Data

    fileprivate init(declared: Set<SensitiveContentType>, detected: Set<SensitiveContentType>, videoDigest: Data) {
        self.declared = declared
        self.detected = detected
        self.videoDigest = videoDigest
    }

    /// Everything declared or detected.
    public var flagged: Set<SensitiveContentType> { declared.union(detected) }

    /// `flagged` in the fixed write order, nudity then violence.
    public var flaggedInOrder: [SensitiveContentType] { SensitiveContentType.allCases.filter(flagged.contains) }

    /// `{"v": 1, "filter": "passed", "flagged": [...]}`: exactly these three keys, `v` an integer
    /// (`JSONSerialization` writes it `1`).
    public var policyValue: [String: any Sendable] {
        ["v": Self.version, "filter": "passed", "flagged": flaggedInOrder.map(\.rawValue)]
    }
}

/// The first of two steps: what the system's analysis found in a recording, for its creator to see before they answer. It
/// holds nothing the creator said. Only `SafetyFilter.analyze` creates one (the initializer is file-private), from an
/// analysis that finished.
///
/// It can't be stored: when the app was closed in between, analyze again.
public struct SafetyAnalysis: Equatable, Sendable {
    /// The types it found; empty when it named none.
    public let found: Set<SensitiveContentType>
    /// Whether it found something sensitive that it gave no type, or one outside the vocabulary. An app then says that
    /// something sensitive was found, and leaves both questions open for the creator to answer.
    public let foundUnnamed: Bool
    /// The digest of the analyzed file's video, 32 bytes, which the second step hands on.
    public let videoDigest: Data

    fileprivate init(found: Set<SensitiveContentType>, foundUnnamed: Bool, videoDigest: Data) {
        self.found = found
        self.foundUnnamed = foundUnnamed
        self.videoDigest = videoDigest
    }
}

/// The result of the two steps: the creator's answers, and beside them what the analysis found. The answers are what the
/// recording's policy says, as content categories (`ContentMarking.contentCategories(of:)`). An `arkavo:classification` is
/// written from a `SafetyClassification` alone. Only `SafetyFilter.finalize` creates one (the initializer is file-private).
public struct SafetyTagging: Equatable, Sendable {
    /// The types the creator tagged the recording with: the only ones its policy names.
    public let tags: Set<SensitiveContentType>
    /// The types the analysis found. For the app: nothing of this module writes it anywhere.
    public let found: Set<SensitiveContentType>
    /// Whether the analysis found something sensitive without a type (`SafetyAnalysis.foundUnnamed`). For the app, as `found`.
    public let foundUnnamed: Bool
    /// The digest of the analyzed file's video, 32 bytes: the `expectedVideoDigest` to protect the recording with
    /// (ArkavoMediaKit 0.9.0 and later), which refuses any other video. **This is what binds the result to the recording**,
    /// however long the creator took to answer.
    public let videoDigest: Data

    fileprivate init(tags: Set<SensitiveContentType>, analysis: SafetyAnalysis) {
        self.tags = tags
        found = analysis.found
        foundUnnamed = analysis.foundUnnamed
        videoDigest = analysis.videoDigest
    }

    /// Whether the tags leave out something the analysis found, for an app to ask about before it goes on: a type that
    /// isn't tagged, or something without a type when nothing is tagged. Ask by this one: `foundButNotTagged` is empty for
    /// what was found without a type.
    public var overruled: Bool { !foundButNotTagged.isEmpty || (foundUnnamed && tags.isEmpty) }

    /// The types that were found and not tagged: which ones to name when `overruled` is true. It can be empty then, for
    /// something found without a type (`foundUnnamed`), which any tag stands for.
    public var foundButNotTagged: Set<SensitiveContentType> { found.subtracting(tags) }
}

/// Why there is no result. The app then protects nothing.
public enum SafetyFilterError: Error, Equatable {
    /// Analysis is off on this device.
    case analysisOff
    /// The analysis threw.
    case analysisFailed
    /// Sensitive content with no type, or a type outside the vocabulary. From `SafetyFilter.classify` alone: a creator who
    /// answers after the analysis is told of it (`SafetyAnalysis.foundUnnamed`).
    case unlabeledSensitiveContent
    /// There is no file, or it isn't one that can be protected: it needs one video track, in one H.264 format, that reads
    /// to its end. Another try gives the same.
    case unreadableVideo
    /// The file couldn't be read now, for example because the device locked or the system ended the read. Another try can
    /// succeed.
    case readFailed
    /// The file changed while it was analyzed: its content, or anything else the file system keeps about it.
    case videoChanged

    /// The fixed word `SafetyFilterOutcome.recordLine(recordingID:)` uses.
    var recordReason: String {
        switch self {
        case .analysisOff: "analysis-off"
        case .analysisFailed: "analysis-failed"
        case .unlabeledSensitiveContent: "unlabeled-sensitive-content"
        case .unreadableVideo: "unreadable-video"
        case .readFailed: "read-failed"
        case .videoChanged: "video-changed"
        }
    }
}

/// One outcome, for an app that keeps a record of them on the device.
public enum SafetyFilterOutcome: Equatable, Sendable {
    case passed(SafetyClassification)
    case tagged(SafetyTagging)
    case refused(SafetyFilterError)

    /// The recording's local id and fixed words only: never a title, path, frame, policy, key or token.
    public func recordLine(recordingID: UUID) -> String {
        let list = { (types: Set<SensitiveContentType>) in
            "[" + SensitiveContentType.allCases.filter(types.contains).map(\.rawValue).joined(separator: ", ") + "]"
        }
        switch self {
        case let .passed(classification):
            return "recording \(recordingID.uuidString.lowercased()): passed; flagged \(list(classification.flagged)); "
                + "declared \(list(classification.declared)); detected \(list(classification.detected))"
        case let .tagged(tagging):
            return "recording \(recordingID.uuidString.lowercased()): tagged \(list(tagging.tags)); "
                + "found \(list(tagging.found))\(tagging.foundUnnamed ? " and something unnamed" : ""); "
                + "found but not tagged \(list(tagging.foundButNotTagged))"
        case let .refused(error):
            return "recording \(recordingID.uuidString.lowercased()): refused (\(error.recordReason))"
        }
    }
}

public enum SafetyFilter {
    /// Classifies the plaintext recording in one step: what the creator declared, and what the system's analysis found
    /// whatever they declared. Call it before any encryption, with the very file that is protected next: a recording that is
    /// converted first is classified after that.
    ///
    /// Throws a `SafetyFilterError` for an analysis that can't run, didn't finish or found something it can't name, and
    /// `CancellationError` when the task was cancelled. There is no classification without a finished analysis.
    /// - Parameter progress: The analyzer's own (`SensitiveContentAnalyzing.analyzeVideo(at:progress:)`).
    public static func classify(
        videoAt url: URL,
        declaration: ContentDeclaration,
        analyzer: any SensitiveContentAnalyzing,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> SafetyClassification {
        let analysis = try await analyze(videoAt: url, analyzer: analyzer, progress: progress)
        // What has no name cannot be written truthfully in the closed vocabulary.
        guard !analysis.foundUnnamed else { throw SafetyFilterError.unlabeledSensitiveContent }
        return SafetyClassification(declared: declaration.declaredTypes, detected: analysis.found,
                                    videoDigest: analysis.videoDigest)
    }

    /// The first of two steps: runs the system's analysis on the plaintext recording, for its creator to see what it found
    /// before they answer. Call it as `classify` is called, with the very file that is protected next.
    ///
    /// Throws a `SafetyFilterError` for an analysis that can't run or didn't finish and for a file that changed meanwhile, and
    /// `CancellationError` when the task was cancelled; then there is nothing to finalize. The file is read once for its
    /// digest (`RecordedVideo`) before the analysis reads it.
    /// - Parameter progress: The analyzer's own (`SensitiveContentAnalyzing.analyzeVideo(at:progress:)`).
    public static func analyze(
        videoAt url: URL,
        analyzer: any SensitiveContentAnalyzing,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> SafetyAnalysis {
        guard analyzer.isAnalysisEnabled else { throw SafetyFilterError.analysisOff }
        let file = try FileState(url)
        let videoDigest: Data
        do {
            videoDigest = try await RecordedVideo.digest(of: url)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if error is RecordedVideo.Unreadable { throw SafetyFilterError.unreadableVideo }
            // A file that is gone since is no failed read.
            _ = try FileState(url)
            throw SafetyFilterError.readFailed
        }
        let findings: SensitiveContentFindings
        do {
            findings = try await analyzer.analyzeVideo(at: url, progress: progress)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw SafetyFilterError.analysisFailed
        }
        try Task.checkCancellation()
        guard try FileState(url) == file else { throw SafetyFilterError.videoChanged }
        var found: Set<SensitiveContentType> = []
        var foundUnnamed = findings.isSensitive && findings.detected.isEmpty
        for type in findings.detected {
            switch type {
            case .sexuallyExplicit: found.insert(.nudity)
            case .goreOrViolence: found.insert(.violence)
            case .unrecognized: foundUnnamed = true
            }
        }
        return SafetyAnalysis(found: found, foundUnnamed: foundUnnamed, videoDigest: videoDigest)
    }

    /// The second step: the creator's two answers, given once they saw what the analysis found, are the recording's tags.
    ///
    /// It doesn't look at the file again: `SafetyTagging.videoDigest` holds the video that is protected to the one that was
    /// analyzed. Answers that change are another call with the same analysis.
    public static func finalize(_ analysis: SafetyAnalysis, tags: ContentDeclaration) -> SafetyTagging {
        SafetyTagging(tags: tags.declaredTypes, analysis: analysis)
    }

    /// Which file is at a path, and its last change: of its content (the modification time) and of anything the file
    /// system keeps about it (the status change time).
    private struct FileState: Equatable {
        let device: Int32
        let file: UInt64
        let size: Int64
        let changed: [Int]

        init(_ url: URL) throws {
            var status = stat()
            guard stat(url.path, &status) == 0 else {
                throw errno == ENOENT ? SafetyFilterError.unreadableVideo : .readFailed
            }
            device = status.st_dev
            file = status.st_ino
            size = status.st_size
            changed = [status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec,
                       status.st_ctimespec.tv_sec, status.st_ctimespec.tv_nsec]
        }
    }
}

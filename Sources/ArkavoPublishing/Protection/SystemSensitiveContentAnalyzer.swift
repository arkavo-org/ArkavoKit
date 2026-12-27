import Foundation
import SensitiveContentAnalysis

/// Apple's on-device Sensitive Content Analysis. Needs the `com.apple.developer.sensitivecontentanalysis.client`
/// entitlement (`["analysis"]`), and Sensitive Content Warning or Communication Safety turned on: otherwise
/// `analysisPolicy` reads `.disabled` and `SafetyFilter` refuses.
///
/// iOS 27 or later, because `SCSensitivityAnalysis.detectedTypes` is: before it the system can't say what it found, and
/// nothing here guesses.
@available(iOS 27.0, macOS 27.0, *)
public struct SystemSensitiveContentAnalyzer: SensitiveContentAnalyzing {
    public init() {}

    public var isAnalysisEnabled: Bool {
        switch SCSensitivityAnalyzer().analysisPolicy {
        case .simpleInterventions, .descriptiveInterventions: true
        case .disabled: false
        @unknown default: false
        }
    }

    public func analyzeVideo(at url: URL,
                             progress: @escaping @Sendable (Double) -> Void) async throws -> SensitiveContentFindings {
        // The handler is not Sendable: create and await it here, in one function. Its progress can go from 0 to 1 at once.
        let handler = SCSensitivityAnalyzer().videoAnalysis(forFileAt: url)
        let systemProgress = handler.progress
        let observation = systemProgress.observe(\.fractionCompleted, options: [.new]) { _, change in
            if let fraction = change.newValue { progress(fraction) }
        }
        defer { observation.invalidate() }
        let analysis = try await withTaskCancellationHandler {
            try await handler.hasSensitiveContent()
        } onCancel: {
            systemProgress.cancel()
        }
        return Self.findings(isSensitive: analysis.isSensitive, detectedTypes: analysis.detectedTypes)
    }

    static func findings(
        isSensitive: Bool,
        detectedTypes: Set<SCSensitivityAnalysis.ContentType>
    ) -> SensitiveContentFindings {
        let detected = Set(detectedTypes.map { type -> SensitiveContentFindings.Detected in
            switch type {
            case .sexuallyExplicit: .sexuallyExplicit
            case .goreOrViolence: .goreOrViolence
            default: .unrecognized
            }
        })
        return SensitiveContentFindings(isSensitive: isSensitive, detected: detected)
    }
}

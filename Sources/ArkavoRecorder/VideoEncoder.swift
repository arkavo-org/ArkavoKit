@preconcurrency import AVFoundation
import CoreVideo
import VideoToolbox
import AudioToolbox
import ArkavoStreaming
import ArkavoMedia

/// Media the file writer didn't get, by reason (#44). Buffers that arrive while paused aren't
/// counted: dropping them is what a pause does.
struct DroppedMedia: Equatable, Sendable, CustomStringConvertible {
    struct Counts: Equatable, Sendable {
        /// The writer wasn't writing (it failed, or was finishing)
        var notWriting = 0
        /// Audio before the first video frame started the session
        var beforeSession = 0
        /// Stamped before the recording's start
        var beforeStart = 0
        /// Video stamped no later than the previous frame; audio that would take its input's
        /// track back (see `VideoEncoder.encodeAudioSample(_:sourceID:)`)
        var outOfOrder = 0
        /// Audio for a source the recording has no input for
        var noInput = 0
        /// Audio whose timing couldn't be rewritten onto the file's timeline
        var retimeFailed = 0
        /// The input wasn't ready for more: a real-time input that fell behind. Known only when
        /// the append is tried, after the other checks, so a buffer dropped for one of those is
        /// counted there instead
        var notReady = 0
        /// The input refused the buffer
        var rejected = 0

        var total: Int { notWriting + beforeSession + beforeStart + outOfOrder + noInput + retimeFailed + notReady + rejected }
    }

    var video = Counts()
    var audio = Counts()

    var description: String {
        func line(_ c: Counts) -> String {
            "\(c.total) (not ready \(c.notReady), rejected \(c.rejected), not writing \(c.notWriting), "
                + "before session \(c.beforeSession), before start \(c.beforeStart), out of order \(c.outOfOrder), "
                + "no input \(c.noInput), retime failed \(c.retimeFailed))"
        }
        return "video \(line(video)), audio \(line(audio))"
    }
}

/// Encodes video and audio to MOV files using AVAssetWriter
/// Supports optional simultaneous streaming via RTMP using VTCompressionSession
///
/// Thread Safety: This is an actor to ensure all mutable state is accessed safely.
/// All encoding operations are serialized through the actor's executor.
public actor VideoEncoder {
    // MARK: - Properties

    private var assetWriter: AVAssetWriter?
    /// The file's video track; nil for an audio-only recording
    private var videoReceiver: AVAssetWriterInput.PixelBufferReceiver?
    private var audioReceivers: [String: AVAssetWriterInput.SampleBufferReceiver] = [:]  // sourceID -> audio track

    // ArkavoMedia encoders for streaming
    private var streamVideoEncoder: ArkavoMedia.VideoEncoder?
    private var streamAudioEncoder: ArkavoMedia.AudioEncoder?

    private var outputURL: URL?
    private var startTime: CMTime?
    /// The last video frame taken, on the file's (or stream's) timeline; nil until the first
    private var lastVideoTimestamp: CMTime?
    private var isPaused: Bool = false
    /// Set by `resume()`: the next sample measures how long the pause lasted
    private var resumePending: Bool = false
    private var totalPausedDuration: CMTime = .zero
    /// End of the latest media appended to the file, on the file's timeline
    private var appendedMediaEnd: CMTime = .zero
    /// Each audio input's latest appended buffer, on the file's timeline. Forgotten at a resume,
    /// which moves the rest of the recording back to close the pause.
    private var lastAudioAppended: [String: (start: CMTime, end: CMTime)] = [:]
    /// Whether the writer's session has started. It starts once per recording, so this stays true
    /// even when the buffer that started it isn't taken; `startTime == nil` means the file's
    /// timeline has no zero point yet.
    private var sessionStarted: Bool = false
    /// Whether the file got at least one video frame or audio sample
    private var appendedMedia: Bool = false
    /// What this recording dropped so far; reset when a recording starts (#44)
    private(set) var droppedMedia = DroppedMedia()

    public private(set) var isRecording: Bool = false
    /// True while `finishRecording()` waits for the file to be finished
    private var isFinishing: Bool = false

    // Streaming support — per-destination state for simulcast fan-out
    struct StreamDestination {
        let id: String
        let publisher: RTMPPublisher
        var videoSendTask: Task<Void, Never>?
        var audioSendTask: Task<Void, Never>?
        var videoContinuation: AsyncStream<EncodedVideoFrame>.Continuation?
        var audioContinuation: AsyncStream<EncodedAudioFrame>.Continuation?
        var sentVideoSequenceHeader: Bool = false
        var sentAudioSequenceHeader: Bool = false
    }
    private var streamDestinations: [String: StreamDestination] = [:]
    /// Connection errors from the most recent `startStreaming(to:)` call, keyed by destination id.
    /// Populated when individual destinations fail during simulcast fan-out — surviving destinations continue streaming.
    public private(set) var streamConnectionErrors: [String: String] = [:]
    private var ntdfStreamingManager: NTDFStreamingManager?
    private var isNTDFStreaming: Bool = false
    private struct StreamDestinationDescriptor: Equatable, Sendable {
        let id: String
        let url: String
        let platform: String
        let streamKey: String
    }

    private enum ActiveStreamStart: Equatable, Sendable {
        case rtmp([StreamDestinationDescriptor])
        case ntdf(kasURL: URL, rtmpURL: String, streamKey: String)
    }

    /// Guards against concurrent/reentrant `startStreaming` and `startNTDFStreaming` calls across awaits.
    /// Concurrent callers only join the in-flight start when their requested operation matches it;
    /// mismatched concurrent starts fail immediately with `StreamingError.alreadyStreaming`.
    private var activeStreamStart: ActiveStreamStart?
    private var activeStreamDescriptor: ActiveStreamStart?
    private var streamStartGeneration: UInt64 = 0
    private var stopRequestedDuringStreamStart: Bool = false
    private var isStoppingStream: Bool = false
    private var pendingCancelledDestinationIDs: Set<String> = []
    private var streamStartWaiters: [CheckedContinuation<Void, any Error>] = []

    /// Tests: streaming with no RTMP destination (see `startStreamingForTesting(onEncodedVideo:)`)
    private var streamsWithoutDestinationForTesting = false
    /// Tests: awaited once `finishRecording()` has begun, before the file is finished
    private var finishingHookForTesting: (@Sendable () async -> Void)?
    /// Tests: awaited once `startStreaming` has marked `activeStreamStart != nil`, before connecting
    private var streamStartHookForTesting: (@Sendable () async -> Void)?
    /// Tests: what the next appends to the file get instead of the writer's answer, in order
    private var refusalsForTesting: [RefusalForTesting] = []

    /// Whether any streaming (regular RTMP or NTDF) is active
    private var isStreaming: Bool { !streamDestinations.isEmpty || streamsWithoutDestinationForTesting }
    public var isStreamingActive: Bool { isStreaming || isNTDFStreaming }

    private var videoFormatDescription: CMFormatDescription?
    private var audioFormatDescription: CMFormatDescription?
    private var streamStartTime: CMTime?
    /// The stream's first video frame, on the capture clock; the stream's timeline starts there
    private var streamVideoBase: CMTime?
    /// The last video frame sent to the stream, on the stream's timeline
    private var lastStreamVideoTime: CMTime?
    private var lastStreamAudioTimestamp: CMTime = .zero

    // Encoding settings - adaptive based on system capabilities
    private let quality: StreamQuality
    private let videoWidth: Int
    private let videoHeight: Int
    private let frameRate: Int32
    private let videoBitrate: Int
    private let videoBitrateMax: Int  // Maximum bitrate for CBR limiting
    private let audioBitrate: Int

    // Quality presets for adaptive streaming
    public enum StreamQuality: Sendable {
        case high          // 1080p@30fps, 4500kbps - Good CPU, good network
        case balanced      // 1080p@30fps, 3500kbps - Default, best compatibility
        case performance   // 720p@30fps, 2500kbps - Lower CPU/network
        case auto          // Automatically select based on system

        var mediaQuality: ArkavoMedia.VideoEncoder.StreamQuality {
            switch self {
            case .high:
                return .high
            case .balanced:
                return .balanced
            case .performance:
                return .performance
            case .auto:
                return .auto
            }
        }

        var config: (width: Int, height: Int, fps: Int32, bitrate: Int, maxBitrate: Int) {
            switch self {
            case .high:
                return (1920, 1080, 30, 4_500_000, 5_000_000)
            case .balanced:
                return (1920, 1080, 30, 3_500_000, 4_000_000)
            case .performance:
                return (1280, 720, 30, 2_500_000, 3_000_000)
            case .auto:
                return StreamQuality.detectOptimalQuality()
            }
        }

        private static func detectOptimalQuality() -> (width: Int, height: Int, fps: Int32, bitrate: Int, maxBitrate: Int) {
            let cpuCount = ProcessInfo.processInfo.processorCount

            // High-end: 8+ cores (M1/M2/M3 Pro/Max, i9, etc.)
            if cpuCount >= 8 {
                print("🎥 Auto-detected HIGH quality (CPU cores: \(cpuCount))")
                return StreamQuality.high.config
            }
            // Mid-range: 4-7 cores (M1/M2 base, i5/i7)
            else if cpuCount >= 4 {
                print("🎥 Auto-detected BALANCED quality (CPU cores: \(cpuCount))")
                return StreamQuality.balanced.config
            }
            // Low-end: <4 cores
            else {
                print("🎥 Auto-detected PERFORMANCE quality (CPU cores: \(cpuCount))")
                return StreamQuality.performance.config
            }
        }
    }

    // MARK: - Errors

    public enum StreamingError: Error, Equatable, CustomStringConvertible, Sendable {
        case allDestinationsFailed(String)
        case alreadyStreaming

        public var description: String {
            switch self {
            case .allDestinationsFailed(let summary):
                return "All RTMP destinations failed to connect: \(summary)"
            case .alreadyStreaming:
                return "A stream with different settings is already active or starting"
            }
        }
    }

    // MARK: - Public Methods

    public init(quality: StreamQuality = .auto) {
        // Configure encoding parameters based on quality preset
        self.quality = quality
        let config = quality.config
        self.videoWidth = config.width
        self.videoHeight = config.height
        self.frameRate = config.fps
        self.videoBitrate = config.bitrate
        self.videoBitrateMax = config.maxBitrate
        self.audioBitrate = 128_000  // 128 kbps AAC - standard for all qualities

        print("🎥 VideoEncoder initialized: \(videoWidth)x\(videoHeight)@\(frameRate)fps, bitrate=\(videoBitrate/1000)kbps (max=\(videoBitrateMax/1000)kbps)")
    }

    /// Starts recording to the specified output file
    /// - Parameters:
    ///   - url: Output file URL
    ///   - title: Recording title for metadata
    ///   - audioSourceIDs: Optional array of audio source IDs to pre-create tracks for
    ///   - videoEnabled: Whether to include video track (false for audio-only recording)
    public func startRecording(to url: URL, title: String, audioSourceIDs: [String] = [], videoEnabled: Bool = true) async throws {
        guard !isRecording else { return }
        // The recording being finished still owns the writer state until it is done
        guard !isFinishing else { throw RecorderError.recordingFailed }

        outputURL = url

        // Remove existing file if present
        try? FileManager.default.removeItem(at: url)

        // Use appropriate file type: .mov for video, .m4a for audio-only
        let fileType: AVFileType = videoEnabled ? .mov : .m4a

        // Create asset writer
        assetWriter = try AVAssetWriter(url: url, fileType: fileType)

        guard let assetWriter = assetWriter else {
            throw RecorderError.encodingFailed
        }

        // Setup video input only if video is enabled
        if videoEnabled {
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: videoWidth,
                AVVideoHeightKey: videoHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: videoBitrate,
                    AVVideoExpectedSourceFrameRateKey: frameRate,
                    // Use High profile for better compression/quality
                    // High profile is widely supported and provides smaller file sizes
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264High41,
                    // Disable frame reordering for RTMP compatibility
                    AVVideoAllowFrameReorderingKey: false,
                    // Set max keyframe interval (2 seconds)
                    AVVideoMaxKeyFrameIntervalKey: Int(frameRate * 2)
                ],
                // Add color space metadata for proper color reproduction
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ]
            ]

            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            // Deprecated, with no receiver equivalent: appendImmediately alone leaves the input
            // offline, and the writer then refuses video to interleave it with audio (after a
            // pause, most of the next second; PauseResumeTests)
            videoInput.expectsMediaDataInRealTime = true
            // The receiver adds the input to the writer. Frames go in with appendImmediately,
            // which never waits for the input.
            let pixelBufferAttributes = CVPixelBufferCreationAttributes(
                pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
                size: CVImageSize(width: videoWidth, height: videoHeight),
                compatibility: [.metalTexture]
            )
            videoReceiver = assetWriter.inputPixelBufferReceiver(for: videoInput, pixelBufferAttributes: pixelBufferAttributes)
        } else {
            // Audio-only mode: no video track
            videoReceiver = nil
            print("🎵 VideoEncoder: Audio-only mode enabled (no video track)")
        }

        // Pre-create audio inputs for known sources
        // This must be done BEFORE start() because you cannot add inputs after writing starts
        audioReceivers = [:]
        print("🎵 VideoEncoder: Pre-creating audio inputs for \(audioSourceIDs.count) source(s): \(audioSourceIDs)")
        for sourceID in audioSourceIDs {
            print("🎵 VideoEncoder: Creating audio input for: \(sourceID)")
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000.0,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: audioBitrate,  // 128 kbps
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,  // Force AAC-LC profile
                AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant  // CBR
            ]

            let newInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            newInput.expectsMediaDataInRealTime = true  // See the video input

            // Add metadata to identify the source
            let sourceMetadata = AVMutableMetadataItem()
            sourceMetadata.key = "source" as NSString
            sourceMetadata.value = sourceID as NSString
            newInput.metadata = [sourceMetadata]

            audioReceivers[sourceID] = assetWriter.inputReceiver(for: newInput)
            print("✅ VideoEncoder: Pre-created AAC audio track for source: \(sourceID)")
        }
        print("🎵 VideoEncoder: Total audio inputs created: \(audioReceivers.count)")

        // Add metadata
        assetWriter.metadata = createMetadata(title: title)

        // Start writing
        do {
            try assetWriter.start()
        } catch {
            print("❌ VideoEncoder: Failed to start asset writer")
            print("   Error: \(error.localizedDescription)")
            throw RecorderError.encodingFailed
        }

        isRecording = true
        print("✅ VideoEncoder: Recording started. isRecording = \(isRecording)")
        startTime = nil
        lastVideoTimestamp = nil
        isPaused = false
        resumePending = false
        totalPausedDuration = .zero
        appendedMediaEnd = .zero
        lastAudioAppended = [:]
        sessionStarted = false
        appendedMedia = false
        droppedMedia = DroppedMedia()
    }

    /// Finishes recording and returns the output URL.
    /// Throws `RecorderError.noMediaWritten`, and removes the file, when no video frame
    /// or audio sample reached it.
    public func finishRecording() async throws -> URL {
        guard isRecording else {
            print("❌ finishRecording: Not currently recording")
            throw RecorderError.encodingFailed
        }

        guard let assetWriter = assetWriter else {
            print("❌ finishRecording: Asset writer is nil")
            throw RecorderError.encodingFailed
        }

        guard let outputURL = outputURL else {
            print("❌ finishRecording: Output URL is nil")
            throw RecorderError.encodingFailed
        }

        isRecording = false
        isFinishing = true
        defer { isFinishing = false }
        // A pause belongs to the recording; a stream that continues takes media again.
        isPaused = false
        resumePending = false
        if let finishingHookForTesting { await finishingHookForTesting() }

        print("📊 Media appended: \(appendedMedia), Asset writer status: \(assetWriter.status.rawValue)")
        if droppedMedia.video.total + droppedMedia.audio.total > 0 {
            print("⚠️ VideoEncoder: this recording dropped \(droppedMedia)")
        }

        // Handle based on session and writer state
        if !appendedMedia {
            if assetWriter.status == .writing {
                print("⚠️ No media was written, cancelling asset writer")
                assetWriter.cancelWriting()
            }
        } else if assetWriter.status == .writing {
            print("📝 Marking inputs as finished...")

            // Always finish the inputs before finishWriting()
            if let videoReceiver {
                videoReceiver.finish()
                print("  ✓ Video input marked as finished")
            }

            for (sourceID, audioReceiver) in audioReceivers {
                audioReceiver.finish()
                print("  ✓ Audio input [\(sourceID)] marked as finished")
            }

            // Finish writing - this writes the moov atom
            print("⏳ Finishing asset writer...")
            await assetWriter.finishWriting()
            print("✅ Asset writer finished with status: \(assetWriter.status.rawValue)")

            // Verify completion
            if assetWriter.status != .completed {
                print("❌ Asset writer did not complete successfully: \(assetWriter.status.rawValue)")
                if let error = assetWriter.error {
                    print("   Error: \(error.localizedDescription)")
                }
            }
        } else if assetWriter.status == .failed {
            print("❌ Asset writer already failed: \(assetWriter.error?.localizedDescription ?? "Unknown")")
            // Don't call finishWriting on failed writer, just throw below
        } else {
            // Status is .unknown, .cancelled, or .completed already
            print("⚠️ Asset writer in unexpected state: \(assetWriter.status.rawValue), attempting to finish anyway")
            // Try to finish if possible - better than leaving file corrupted
            if assetWriter.status != .cancelled && assetWriter.status != .completed {
                videoReceiver?.finish()
                for (_, audioReceiver) in audioReceivers {
                    audioReceiver.finish()
                }
                await assetWriter.finishWriting()
                print("  Finish attempt completed with status: \(assetWriter.status.rawValue)")
            }
        }

        var failure: Error?
        if assetWriter.status == .failed {
            let errorMessage = assetWriter.error?.localizedDescription ?? "Unknown error"
            let underlyingError = (assetWriter.error as NSError?)?.userInfo[NSUnderlyingErrorKey] as? NSError
            print("❌ Asset writer failed: \(errorMessage)")
            if let underlyingError = underlyingError {
                print("   Underlying error: Domain=\(underlyingError.domain) Code=\(underlyingError.code)")
            }
            failure = assetWriter.error ?? RecorderError.encodingFailed
        }

        // Clean up
        self.assetWriter = nil
        self.videoReceiver = nil
        self.audioReceivers = [:]

        // An empty file is removed even when the writer failed; the writer's error
        // says more than "empty", so it wins
        guard appendedMedia else {
            try? FileManager.default.removeItem(at: outputURL)
            print("❌ Recording is empty, removed")
            throw failure ?? RecorderError.noMediaWritten
        }
        if let failure {
            throw failure
        }

        print("✅ Recording finished successfully")
        return outputURL
    }

    /// Pauses recording
    public func pause() {
        guard isRecording, !isPaused else { return }
        isPaused = true
    }

    /// Resumes recording
    public func resume() {
        guard isRecording, isPaused else { return }
        isPaused = false
        resumePending = true
        lastAudioAppended = [:]
    }

    /// After a resume, moves the rest of the recording back so it continues where the
    /// media before the pause ended. Frames are dropped while paused, so the pause is
    /// measured from the first sample after it; `recordingTime` is that sample's time
    /// since the recording started. Both tracks share the offset, so they stay in sync.
    private func closePauseGap(at recordingTime: CMTime) {
        guard resumePending else { return }
        resumePending = false
        let paused = CMTimeSubtract(recordingTime, appendedMediaEnd)
        if CMTimeCompare(paused, totalPausedDuration) > 0 {
            totalPausedDuration = paused
        }
    }

    /// `buffer` moved to start at `presentationTime`, keeping each sample's own duration. A
    /// timing entry's duration is per sample: giving it the whole buffer's 20 ms made each
    /// 960-frame PCM buffer claim 19.2 s, and with video the writer then held audio back (#44).
    static func retimed(_ buffer: CMSampleBuffer, to presentationTime: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else { return nil }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count) == noErr
        else { return nil }
        let shift = CMTimeSubtract(presentationTime, CMSampleBufferGetPresentationTimeStamp(buffer))
        for index in timings.indices {
            timings[index].presentationTimeStamp = CMTimeAdd(timings[index].presentationTimeStamp, shift)
            timings[index].decodeTimeStamp = .invalid
        }
        var adjustedBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: buffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timings,
            sampleBufferOut: &adjustedBuffer
        )
        return status == noErr ? adjustedBuffer : nil
    }

    /// Current recording duration
    public var duration: TimeInterval {
        guard startTime != nil else { return 0 }
        // lastVideoTimestamp is already normalized to start at zero, without pauses.
        // Fall back to appendedMediaEnd so audio-only recordings report their real duration.
        if let lastVideoTimestamp, lastVideoTimestamp.isNumeric {
            return max(0, CMTimeGetSeconds(lastVideoTimestamp))
        }
        if appendedMediaEnd.isNumeric {
            return max(0, CMTimeGetSeconds(appendedMediaEnd))
        }
        return 0
    }

    // MARK: - Frame Encoding

    /// Encodes a video frame: into the file while recording, unless paused, and into the stream
    /// while streaming. A pause holds back the file only; a live stream goes on through it.
    /// The caller hands the frame over and doesn't change it afterwards: the file writer and the
    /// stream encoder may still be reading it.
    public func encodeVideoFrame(_ pixelBuffer: sending CVPixelBuffer, timestamp: CMTime) {
        let toFile = isRecording && !isPaused
        let toStream = isStreaming || isNTDFStreaming
        guard toFile || toStream else { return }

        // Validate timestamp
        guard timestamp.isNumeric, timestamp.seconds >= 0 else {
            print("⚠️ Invalid timestamp: \(timestamp)")
            return
        }

        let frame = CVReadOnlyPixelBuffer(unsafeBuffer: pixelBuffer)
        if toFile { appendVideoToFile(frame, timestamp: timestamp) }
        if toStream { streamVideo(frame, timestamp: timestamp) }
    }

    /// Appends a frame to the file, on the file's timeline: time since its first frame, less pauses.
    private func appendVideoToFile(_ frame: CVReadOnlyPixelBuffer, timestamp: CMTime) {
        var adjustedTimestamp = timestamp
        guard let videoReceiver else { return }
        guard let assetWriter = assetWriter else { return }

        // Check if asset writer is ready for writing
        guard assetWriter.status == .writing else {
            if assetWriter.status == .failed {
                print("❌ Asset writer failed before encoding could start")
            }
            droppedMedia.video.notWriting += 1
            return
        }

        // Whether the file takes the frame is known only once it's appended, so the timeline it
        // sets (the file's start, a pause's gap) is undone if it isn't (#44)
        let timeline = (startTime, resumePending, totalPausedDuration)
        var appended = false
        defer { if !appended { (startTime, resumePending, totalPausedDuration) = timeline } }

        // The first frame sets the file's start
        if startTime == nil {
            startTime = timestamp
            lastVideoTimestamp = nil
            if !sessionStarted {
                sessionStarted = true
                // Start session at time zero - we'll normalize all timestamps
                assetWriter.startSession(atSourceTime: .zero)
            }
            print("📹 VideoEncoder: Session started, base timestamp \(timestamp.seconds)")
        }

        // Double-check asset writer is still healthy
        guard assetWriter.status == .writing else {
            if assetWriter.status == .failed {
                let errorMessage = assetWriter.error?.localizedDescription ?? "Unknown error"
                let underlyingError = (assetWriter.error as NSError?)?.userInfo[NSUnderlyingErrorKey] as? NSError
                print("❌ Asset writer failed during video encoding: \(errorMessage)")
                if let underlyingError = underlyingError {
                    print("   Underlying error: Domain=\(underlyingError.domain) Code=\(underlyingError.code)")
                }
            }
            droppedMedia.video.notWriting += 1
            return
        }

        // Normalize timestamp relative to recording start
        guard let baseTime = startTime else { return }
        adjustedTimestamp = CMTimeSubtract(timestamp, baseTime)

        // Skip frames from before recording started (can happen with preview running)
        if adjustedTimestamp.seconds < 0 {
            droppedMedia.video.beforeStart += 1
            return
        }

        // Adjust for pauses
        closePauseGap(at: adjustedTimestamp)
        if !totalPausedDuration.seconds.isZero {
            adjustedTimestamp = CMTimeSubtract(adjustedTimestamp, totalPausedDuration)
        }

        // Ensure timestamps are monotonically increasing. The first frame has nothing to follow:
        // compared with a zero start it would fail, and every recording lost it (#44)
        if let lastVideoTimestamp, CMTimeCompare(adjustedTimestamp, lastVideoTimestamp) <= 0 {
            droppedMedia.video.outOfOrder += 1
            return
        }

        // Append pixel buffer to file. False: a real-time input that fell behind; a throw: it failed.
        do {
            guard try refusalForTesting() ?? videoReceiver.appendImmediately(frame, with: adjustedTimestamp) else {
                droppedMedia.video.notReady += 1
                return
            }
        } catch {
            droppedMedia.video.rejected += 1
            print("❌ Failed to append video frame at timestamp \(adjustedTimestamp.seconds): \(error.localizedDescription)")
            if assetWriter.status == .failed {
                let errorMessage = assetWriter.error?.localizedDescription ?? "Unknown error"
                let underlyingError = (assetWriter.error as NSError?)?.userInfo[NSUnderlyingErrorKey] as? NSError
                print("   Asset writer error: \(errorMessage)")
                if let underlyingError = underlyingError {
                    print("   Underlying error: Domain=\(underlyingError.domain) Code=\(underlyingError.code)")
                }
            }
            return
        }
        appended = true
        appendedMedia = true
        lastVideoTimestamp = adjustedTimestamp
        appendedMediaEnd = CMTimeMaximum(appendedMediaEnd, CMTimeAdd(adjustedTimestamp, CMTime(value: 1, timescale: frameRate)))
    }

    /// Sends a frame to the stream on the stream's own timeline: time since the stream's first
    /// frame. A recording's start, pause, resume or finish doesn't move it, so it never goes back.
    private func streamVideo(_ frame: CVReadOnlyPixelBuffer, timestamp: CMTime) {
        guard let encoder = streamVideoEncoder else { return }
        let base = streamVideoBase ?? timestamp
        let streamTime = CMTimeSubtract(timestamp, base)
        guard streamTime.seconds >= 0 else { return }
        if let lastStreamVideoTime, CMTimeCompare(streamTime, lastStreamVideoTime) <= 0 { return }
        streamVideoBase = base
        lastStreamVideoTime = streamTime
        do {
            try frame.withUnsafeBuffer { try encoder.encode($0, timestamp: streamTime) }
            streamFrameCount += 1
        } catch {
            print("❌ Stream video encoder failed: \(error)")
        }
    }

    private var streamFrameCount: Int = 0

    /// Encodes an audio sample from a specific source
    /// - Parameters:
    ///   - sampleBuffer: Audio sample buffer (must be 48kHz PCM stereo)
    ///   - sourceID: Unique identifier for the audio source (e.g., "microphone", "screen", "remote-camera-123")
    public func encodeAudioSample(_ sampleBuffer: CMSampleBuffer, sourceID: String) {
        // A pause holds back the file only; a live stream goes on through it.
        let toFile = isRecording && !isPaused
        let toStream = isStreaming || isNTDFStreaming
        guard toFile || toStream else { return }

        guard CMSampleBufferIsValid(sampleBuffer) else {
            return
        }

        if toFile { appendAudioToFile(sampleBuffer, sourceID: sourceID) }

        // Stream audio for RTMP — accept mixed output (from AudioMixer) or direct microphone
        if toStream, let encoder = streamAudioEncoder, (sourceID == "mixed" || sourceID == "microphone") {
            // Feed PCM audio to encoder for AAC conversion
            lastRealStreamAudio = CMClockGetTime(CMClockGetHostTimeClock())
            encoder.feed(sampleBuffer)
        }
    }

    /// Appends a source's audio to its track in the file, on the file's timeline.
    private func appendAudioToFile(_ sampleBuffer: CMSampleBuffer, sourceID: String) {
        guard let writer = assetWriter, writer.status == .writing else {
            droppedMedia.audio.notWriting += 1
            return
        }

        // With video, the first video frame starts the session
        let isAudioOnly = videoReceiver == nil
        guard isAudioOnly || startTime != nil else {
            droppedMedia.audio.beforeSession += 1
            return
        }

        // Get audio input for this source (must have been pre-created during startRecording)
        guard let audioReceiver = audioReceivers[sourceID] else {
            print("⚠️ No audio input exists for source: \(sourceID). Audio inputs must be pre-created before recording starts.")
            droppedMedia.audio.noInput += 1
            return
        }

        // Validate presentation timestamp before anchoring startTime or retiming
        let originalTimestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard originalTimestamp.isNumeric, originalTimestamp.seconds >= 0 else {
            print("⚠️ Invalid audio timestamp: \(originalTimestamp)")
            droppedMedia.audio.retimeFailed += 1
            return
        }

        // As for video: the timeline this sample sets is undone unless the file takes it (#44)
        let timeline = (startTime, resumePending, totalPausedDuration)
        var appended = false
        defer { if !appended { (startTime, resumePending, totalPausedDuration) = timeline } }

        // Audio-only: the first sample sets the file's start
        if isAudioOnly && startTime == nil {
            startTime = originalTimestamp
            if !sessionStarted {
                sessionStarted = true
                writer.startSession(atSourceTime: .zero)
            }
            print("🎵 VideoEncoder: Audio-only session started, base timestamp \(originalTimestamp.seconds)")
        }

        // Normalize audio timestamp relative to recording start (same as video)
        guard let baseTime = startTime else { return }
        var adjustedTimestamp = CMTimeSubtract(originalTimestamp, baseTime)

        // Skip audio from before recording started
        if adjustedTimestamp.seconds < 0 {
            droppedMedia.audio.beforeStart += 1
            return
        }

        // Adjust for pauses
        closePauseGap(at: adjustedTimestamp)
        if !totalPausedDuration.seconds.isZero {
            adjustedTimestamp = CMTimeSubtract(adjustedTimestamp, totalPausedDuration)
        }

        // Keep each audio track moving forward, as video is. A buffer that starts no later
        // than its input's previous one, or overlaps what the input already wrote by more
        // than half its own length, is late (e.g. a capture callback that landed after a
        // recording's drained tail) and would take the track back. Smaller overlaps are clock
        // drift and resampling, which leave consecutive buffers a little early.
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let hasValidDuration = duration.isNumeric && duration.seconds >= 0
        if let last = lastAudioAppended[sourceID] {
            let startsBack = CMTimeCompare(adjustedTimestamp, last.start) <= 0
            let overlapsBack = hasValidDuration && CMTimeCompare(
                CMTimeSubtract(last.end, adjustedTimestamp),
                CMTimeMultiplyByRatio(duration, multiplier: 1, divisor: 2)
            ) > 0
            if startsBack || overlapsBack {
                droppedMedia.audio.outOfOrder += 1
                return
            }
        }

        // Create adjusted sample buffer with normalized timing
        guard let finalBuffer = Self.retimed(sampleBuffer, to: adjustedTimestamp) else {
            print("⚠️ Failed to create adjusted audio buffer")
            droppedMedia.audio.retimeFailed += 1
            return
        }

        // Append audio sample to file; the input encodes PCM to AAC. False: a real-time input
        // that fell behind; a throw: it failed.
        // The retimed copy is a new sample buffer. It shares only the captured samples, which
        // nobody writes to, so the writer can read them while the stream encoder does too.
        nonisolated(unsafe) let handedOver = finalBuffer
        do {
            guard try refusalForTesting() ?? audioReceiver.appendImmediately(CMReadySampleBuffer(unsafeBuffer: handedOver)) else {
                droppedMedia.audio.notReady += 1
                return
            }
        } catch {
            droppedMedia.audio.rejected += 1
            print("⚠️ Audio input [\(sourceID)] rejected sample buffer; dropping frame: \(error.localizedDescription)")
            return
        }
        appended = true
        appendedMedia = true
        let end = hasValidDuration ? CMTimeAdd(adjustedTimestamp, duration) : adjustedTimestamp
        lastAudioAppended[sourceID] = (adjustedTimestamp, end)
        appendedMediaEnd = CMTimeMaximum(appendedMediaEnd, end)
    }

    /// Legacy method for backward compatibility - routes to "microphone" source
    public func encodeAudioSample(_ sampleBuffer: CMSampleBuffer) {
        encodeAudioSample(sampleBuffer, sourceID: "microphone")
    }

    // MARK: - Private Methods

    private func createMetadata(title: String) -> [AVMetadataItem] {
        var metadata: [AVMetadataItem] = []

        // Title
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        metadata.append(titleItem)

        // Creator
        let creatorItem = AVMutableMetadataItem()
        creatorItem.identifier = .commonIdentifierCreator
        creatorItem.value = "Arkavo Creator" as NSString
        metadata.append(creatorItem)

        // Software
        let appInfo = Bundle.main.infoDictionary ?? [:]
        let appName = appInfo["CFBundleDisplayName"] as? String
            ?? appInfo["CFBundleName"] as? String
            ?? ProcessInfo.processInfo.processName
        var software = appName
        if let version = appInfo["CFBundleShortVersionString"] as? String, !version.isEmpty {
            software += " v\(version)"
        }
        if let build = appInfo["CFBundleVersion"] as? String, !build.isEmpty {
            software += " (\(build))"
        }
        let softwareItem = AVMutableMetadataItem()
        softwareItem.identifier = .commonIdentifierSoftware
        softwareItem.value = software as NSString
        metadata.append(softwareItem)

        // Creation date
        let dateItem = AVMutableMetadataItem()
        dateItem.identifier = .commonIdentifierCreationDate
        dateItem.value = ISO8601DateFormatter().string(from: Date()) as NSString
        metadata.append(dateItem)

        return metadata
    }

    // MARK: - Streaming Methods

    // Shared frame queue (not per-destination — destinations get their own via fan-out)
    private var silentAudioTask: Task<Void, Never>?
    /// Host time real audio last reached the stream encoder; the silence fallback stays off
    /// while this is recent.
    private var lastRealStreamAudio: CMTime?

    /// Whether the silence fallback should feed a packet at `now`: no real audio for 200 ms.
    private func silenceIsDue(at now: CMTime) -> Bool {
        guard let last = lastRealStreamAudio else { return true }
        return (now - last).seconds > 0.2
    }

    /// Start streaming to one RTMP destination (convenience wrapper)
    public func startStreaming(to destination: RTMPPublisher.Destination, streamKey: String) async throws {
        try await startStreaming(to: [(id: destination.platform, destination: destination, streamKey: streamKey)])
    }

    private static func rtmpDescriptor(
        for destinations: [(id: String, destination: RTMPPublisher.Destination, streamKey: String)]
    ) -> ActiveStreamStart {
        var seenIDs = Set<String>()
        var descriptors: [StreamDestinationDescriptor] = []
        for dest in destinations where seenIDs.insert(dest.id).inserted {
            descriptors.append(StreamDestinationDescriptor(
                id: dest.id,
                url: dest.destination.url,
                platform: dest.destination.platform,
                streamKey: dest.streamKey
            ))
        }
        return .rtmp(descriptors)
    }

    private func isStreamStartCancelled(generation: UInt64) -> Bool {
        stopRequestedDuringStreamStart || streamStartGeneration != generation
    }

    private func finishStreamStart(with result: Result<Void, any Error>) {
        activeStreamStart = nil
        stopRequestedDuringStreamStart = false
        pendingCancelledDestinationIDs.removeAll()
        let waiters = streamStartWaiters
        streamStartWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    /// Start streaming to multiple RTMP destinations simultaneously (simulcast)
    public func startStreaming(to destinations: [(id: String, destination: RTMPPublisher.Destination, streamKey: String)]) async throws {
        guard !isStoppingStream else {
            throw StreamingError.alreadyStreaming
        }
        let request = Self.rtmpDescriptor(for: destinations)
        if let inFlight = activeStreamStart {
            guard inFlight == request else {
                throw StreamingError.alreadyStreaming
            }
            try await withCheckedThrowingContinuation { continuation in
                streamStartWaiters.append(continuation)
            }
            return
        }
        if isStreaming || isNTDFStreaming {
            guard activeStreamDescriptor == request else {
                throw StreamingError.alreadyStreaming
            }
            print("⚠️ Already streaming")
            return
        }
        streamStartGeneration &+= 1
        let generation = streamStartGeneration
        activeStreamStart = request
        stopRequestedDuringStreamStart = false
        pendingCancelledDestinationIDs.removeAll()
        do {
            let activeDescriptor = try await performStartStreaming(to: destinations, generation: generation)
            activeStreamDescriptor = activeDescriptor
            finishStreamStart(with: .success(()))
        } catch {
            finishStreamStart(with: .failure(error))
            throw error
        }
    }

    private func performStartStreaming(
        to destinations: [(id: String, destination: RTMPPublisher.Destination, streamKey: String)],
        generation: UInt64
    ) async throws -> ActiveStreamStart {
        if let streamStartHookForTesting {
            await streamStartHookForTesting()
        }
        if isStreamStartCancelled(generation: generation) {
            throw CancellationError()
        }

        // Deduplicate destination IDs so duplicate entries never open and leak extra RTMPPublishers
        var seenIDs = Set<String>()
        var uniqueDestinations: [(id: String, destination: RTMPPublisher.Destination, streamKey: String)] = []
        for dest in destinations {
            if seenIDs.insert(dest.id).inserted {
                uniqueDestinations.append(dest)
            } else {
                print("⚠️ Skipping duplicate simulcast destination ID: \(dest.id)")
            }
        }

        // Drop any destinations already cancelled via `stopStreaming(id:)` before connecting
        let activeUniqueDestinations = uniqueDestinations.filter { !pendingCancelledDestinationIDs.contains($0.id) }
        if activeUniqueDestinations.isEmpty && !uniqueDestinations.isEmpty {
            throw CancellationError()
        }

        print("📡 Starting RTMP stream to \(activeUniqueDestinations.count) destination(s)...")
        streamConnectionErrors.removeAll()

        // Create shared media encoders using the configured quality (encode once, fan out to all destinations)
        let videoEncoder = ArkavoMedia.VideoEncoder(quality: quality.mediaQuality)
        let audioEncoder: ArkavoMedia.AudioEncoder
        do {
            try videoEncoder.start()
            audioEncoder = try ArkavoMedia.AudioEncoder(bitrate: 128_000)
        } catch {
            videoEncoder.stop()
            throw error
        }

        // Connect all destinations in parallel into a local dictionary so `isStreaming` stays false
        // until startup completes (and a concurrent stop disconnects everything cleanly).
        var connectedDestinations: [String: StreamDestination] = [:]
        await withTaskGroup(of: (id: String, result: Result<StreamDestination, Error>).self) { group in
            for dest in activeUniqueDestinations {
                group.addTask {
                    do {
                        let publisher = RTMPPublisher()
                        try await publisher.connect(to: dest.destination, streamKey: dest.streamKey)
                        try await publisher.sendMetadata(
                            width: self.videoWidth,
                            height: self.videoHeight,
                            framerate: Double(self.frameRate),
                            videoBitrate: Double(self.videoBitrate),
                            audioBitrate: 128_000
                        )
                        print("✅ [\(dest.id)] RTMP connected")
                        return (dest.id, .success(StreamDestination(id: dest.id, publisher: publisher)))
                    } catch {
                        return (dest.id, .failure(error))
                    }
                }
            }

            for await outcome in group {
                switch outcome.result {
                case .success(let destination):
                    if let displaced = connectedDestinations.updateValue(destination, forKey: destination.id) {
                        await displaced.publisher.disconnect()
                    }
                case .failure(let error):
                    let message = error.localizedDescription
                    streamConnectionErrors[outcome.id] = message
                    print("❌ [\(outcome.id)] RTMP connect failed: \(ConsoleOutput.describe(error))")
                }
            }
        }

        // Disconnect any destination individually stopped while connections were in flight
        if !pendingCancelledDestinationIDs.isEmpty {
            for cancelledID in pendingCancelledDestinationIDs {
                if let cancelledDest = connectedDestinations.removeValue(forKey: cancelledID) {
                    await cancelledDest.publisher.disconnect()
                }
            }
        }

        if isStreamStartCancelled(generation: generation)
            || (!uniqueDestinations.isEmpty && uniqueDestinations.allSatisfy { pendingCancelledDestinationIDs.contains($0.id) }) {
            videoEncoder.stop()
            audioEncoder.onFrame = nil
            for dest in connectedDestinations.values {
                await dest.publisher.disconnect()
            }
            throw CancellationError()
        }

        guard !connectedDestinations.isEmpty else {
            videoEncoder.stop()
            audioEncoder.onFrame = nil  // Drop the local reference cleanly so the encoder is freed
            let summary = streamConnectionErrors
                .map { "\($0.key): \($0.value)" }
                .joined(separator: "; ")
            throw StreamingError.allDestinationsFailed(summary)
        }

        // Create per-destination AsyncStreams and send tasks
        for id in connectedDestinations.keys {
            guard var dest = connectedDestinations[id] else { continue }

            let (videoStream, videoCont) = AsyncStream<EncodedVideoFrame>.makeStream(
                bufferingPolicy: .bufferingNewest(30)
            )
            let (audioStream, audioCont) = AsyncStream<EncodedAudioFrame>.makeStream(
                bufferingPolicy: .bufferingNewest(30)
            )
            dest.videoContinuation = videoCont
            dest.audioContinuation = audioCont

            // Per-destination video send task. Every encoded frame is sent: a dropped P-frame
            // breaks the decode chain, and the picture smears until the next keyframe. The
            // sources are already capped at the stream frame rate before encoding.
            let publisher = dest.publisher
            let destId = id
            dest.videoSendTask = Task { [weak self] in
                var frameCount: UInt64 = 0
                for await frame in videoStream {
                    guard let self = self else { break }
                    guard !Task.isCancelled else { break }

                    do {
                        let needsHeader = await self.shouldSendVideoHeader(for: destId)
                        if needsHeader {
                            // Never send P-frames before the AVC sequence header has been sent
                            guard frame.isKeyframe, let formatDesc = frame.formatDescription else {
                                continue
                            }
                            try await publisher.sendVideoSequenceHeader(formatDescription: formatDesc)
                            await self.markVideoHeaderSent(for: destId)
                            print("✅ [\(destId)] Sent video sequence header")
                        }
                        try await publisher.send(video: frame)
                        frameCount += 1
                        if frameCount == 1 || frameCount % 900 == 0 {
                            print("📤 [\(destId)] video #\(frameCount)")
                        }
                    } catch is CancellationError {
                        break
                    } catch {
                        print("❌ [\(destId)] Video send error: \(ConsoleOutput.describe(error))")
                    }
                }
            }

            // Per-destination audio send task
            dest.audioSendTask = Task { [weak self] in
                var audioFrameCount: UInt64 = 0
                for await frame in audioStream {
                    guard let self = self else { break }
                    guard !Task.isCancelled else { break }
                    audioFrameCount += 1
                    if audioFrameCount == 1 || audioFrameCount % 500 == 0 {
                        print("🔊 [\(destId)] audio #\(audioFrameCount) (\(frame.data.count)B)")
                    }
                    do {
                        let needsHeader = await self.shouldSendAudioHeader(for: destId)
                        if needsHeader, let formatDesc = frame.formatDescription {
                            var asc = Data()
                            var size: Int = 0
                            if let cookie = CMAudioFormatDescriptionGetMagicCookie(formatDesc, sizeOut: &size), size > 0 {
                                asc = Data(bytes: cookie, count: size)
                            } else {
                                let byte1: UInt8 = 0x11
                                let byte2: UInt8 = 0x90
                                asc = Data([byte1, byte2])
                            }
                            try await publisher.sendAudioSequenceHeader(asc: asc)
                            await self.markAudioHeaderSent(for: destId)
                            print("✅ [\(destId)] Sent audio sequence header")
                        }
                        try await publisher.send(audio: frame)
                    } catch is CancellationError {
                        break
                    } catch {
                        print("❌ [\(destId)] Audio send error: \(ConsoleOutput.describe(error))")
                    }
                }
            }

            connectedDestinations[id] = dest
        }

        // Capture all continuations locally for the fan-out closures
        // (onFrame is nonisolated, can't access actor-isolated streamDestinations)
        let videoConts = connectedDestinations.values.compactMap { $0.videoContinuation }
        let audioConts = connectedDestinations.values.compactMap { $0.audioContinuation }

        videoEncoder.onFrame = { frame in
            for cont in videoConts { cont.yield(frame) }
        }
        audioEncoder.onFrame = { frame in
            for cont in audioConts { cont.yield(frame) }
        }

        streamDestinations = connectedDestinations
        streamVideoEncoder = videoEncoder
        streamAudioEncoder = audioEncoder
        streamStartTime = startTime ?? CMClockGetTime(CMClockGetHostTimeClock())
        streamVideoBase = nil
        lastStreamVideoTime = nil
        lastStreamAudioTimestamp = .zero

        // Silence fills gaps only, on the host clock the real audio uses. It once ran alongside
        // the real audio stamped from 0, and players stalled on the second timeline.
        lastRealStreamAudio = nil
        startSilentAudioGenerator(encoder: audioEncoder)

        print("✅ RTMP stream started to \(streamDestinations.count) destination(s)")
        let remaining = activeUniqueDestinations.filter { connectedDestinations[$0.id] != nil }
        return Self.rtmpDescriptor(for: remaining)
    }

    /// Stop streaming to all destinations
    public func stopStreaming() async {
        if activeStreamStart != nil {
            stopRequestedDuringStreamStart = true
            streamStartGeneration &+= 1
        }
        guard isStreaming else { return }

        print("📡 Stopping RTMP stream (\(streamDestinations.count) destination(s))...")

        isStoppingStream = true
        defer { isStoppingStream = false }

        silentAudioTask?.cancel()
        silentAudioTask = nil

        // Detach live state synchronously before awaiting publisher disconnects so a concurrent
        // startStreaming() never observes stale `isStreaming == true` during teardown.
        let destinationsToDisconnect = streamDestinations
        streamDestinations.removeAll()
        streamsWithoutDestinationForTesting = false
        activeStreamDescriptor = nil

        streamVideoEncoder?.stop()
        streamAudioEncoder = nil
        streamVideoEncoder = nil
        streamStartTime = nil

        // Tear down all destinations
        for (id, dest) in destinationsToDisconnect {
            dest.videoContinuation?.finish()
            dest.audioContinuation?.finish()
            dest.videoSendTask?.cancel()
            dest.audioSendTask?.cancel()
            await dest.publisher.disconnect()
            print("📡 [\(id)] Disconnected")
        }

        print("✅ RTMP stream stopped")
    }

    // MARK: - Test Seams

    /// Tests: streams without an RTMP destination. Frames take the stream path through the
    /// stream's own video encoder, whose output reaches `onEncodedVideo` as it reaches each
    /// destination's send task. `stopStreaming()` ends it.
    func startStreamingForTesting(onEncodedVideo: @escaping @Sendable (EncodedVideoFrame) -> Void) throws {
        let videoEncoder = ArkavoMedia.VideoEncoder(quality: quality.mediaQuality)
        try videoEncoder.start()
        videoEncoder.onFrame = onEncodedVideo
        streamVideoEncoder = videoEncoder
        streamStartTime = startTime ?? CMClockGetTime(CMClockGetHostTimeClock())
        streamVideoBase = nil
        lastStreamVideoTime = nil
        streamsWithoutDestinationForTesting = true
    }

    /// Tests: `hook` is awaited once `finishRecording()` has begun, when the file takes no more
    /// media, and before the file is finished. Media arriving meanwhile runs as it does while the
    /// file is being finished.
    func setFinishingHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        finishingHookForTesting = hook
    }

    /// Tests: `hook` is awaited while `activeStreamStart` is set, before destinations connect.
    func setStreamStartHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        streamStartHookForTesting = hook
    }

    /// Tests: how the writer refuses a buffer. `notReady`: `appendImmediately` returns false,
    /// as for a real-time input that fell behind. `failed`: it throws, as for a failed writer.
    enum RefusalForTesting: Sendable { case notReady, failed }

    /// Tests: the next appends to the file, video or audio, get `refusals` in order instead of
    /// reaching the writer.
    func refuseAppendsForTesting(_ refusals: [RefusalForTesting]) {
        refusalsForTesting = refusals
    }

    /// The next scripted refusal: false for not ready, a throw for failed; nil when none is left
    private func refusalForTesting() throws -> Bool? {
        guard !refusalsForTesting.isEmpty else { return nil }
        switch refusalsForTesting.removeFirst() {
        case .notReady: return false
        case .failed: throw RecorderError.encodingFailed
        }
    }

    /// Stop streaming to a single destination (others continue)
    public func stopStreaming(id: String) async {
        // Handle stopping a destination while an RTMP start is still in flight
        if case let .rtmp(descriptors) = activeStreamStart,
           descriptors.contains(where: { $0.id == id }) {
            pendingCancelledDestinationIDs.insert(id)
            if descriptors.allSatisfy({ pendingCancelledDestinationIDs.contains($0.id) }) {
                stopRequestedDuringStreamStart = true
                streamStartGeneration &+= 1
            }
        }

        guard let dest = streamDestinations.removeValue(forKey: id) else { return }

        if case let .rtmp(descriptors) = activeStreamDescriptor {
            let remaining = descriptors.filter { $0.id != id }
            activeStreamDescriptor = remaining.isEmpty ? nil : .rtmp(remaining)
        }

        let noDestinationsRemaining = streamDestinations.isEmpty
        if noDestinationsRemaining {
            isStoppingStream = true
            silentAudioTask?.cancel()
            silentAudioTask = nil
            activeStreamDescriptor = nil
            streamVideoEncoder?.stop()
            streamAudioEncoder = nil
            streamVideoEncoder = nil
            streamStartTime = nil
        }
        defer {
            if noDestinationsRemaining {
                isStoppingStream = false
            }
        }

        dest.videoContinuation?.finish()
        dest.audioContinuation?.finish()
        dest.videoSendTask?.cancel()
        dest.audioSendTask?.cancel()
        await dest.publisher.disconnect()
        print("📡 [\(id)] Disconnected (remaining: \(streamDestinations.count))")

        if noDestinationsRemaining {
            print("✅ All RTMP streams stopped")
        }
    }

    /// Generates silent PCM audio and feeds it to the audio encoder whenever no real audio has
    /// arrived for 200 ms, so the RTMP stream always has the audio track its metadata declares
    /// (YouTube requires one). Packets are stamped with the host clock, the clock the mic,
    /// desktop audio and Muse voice use, so silence and real audio share one timeline.
    private func startSilentAudioGenerator(encoder: ArkavoMedia.AudioEncoder) {
        // 48kHz stereo Int16 PCM, 1024 frames per AAC packet
        let sampleRate: Double = 48000
        let channels: UInt32 = 2
        let framesPerPacket: Int = 1024
        let bytesPerFrame = Int(channels) * MemoryLayout<Int16>.size
        let bufferSize = framesPerPacket * bytesPerFrame
        let interval = Double(framesPerPacket) / sampleRate // ~21.3ms

        // Cache the format description once — it never changes for the duration of the stream.
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var cachedFormatDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &cachedFormatDesc
        )
        guard let formatDesc = cachedFormatDesc else {
            print("❌ Silent audio generator: failed to create format description")
            return
        }

        silentAudioTask = Task { [weak self] in
            let silentData = Data(count: bufferSize) // all zeros = silence
            let packetDuration = CMTime(value: CMTimeValue(framesPerPacket), timescale: CMTimeScale(sampleRate))

            func silentBuffer(at pts: CMTime) -> CMSampleBuffer? {
                var blockBuffer: CMBlockBuffer?
                let createStatus = CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault,
                    memoryBlock: nil,
                    blockLength: bufferSize,
                    blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil,
                    offsetToData: 0,
                    dataLength: bufferSize,
                    flags: 0,
                    blockBufferOut: &blockBuffer
                )
                guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

                let copyStatus = silentData.withUnsafeBytes { rawPtr -> OSStatus in
                    guard let baseAddress = rawPtr.baseAddress else {
                        return kCMBlockBufferBadPointerParameterErr
                    }
                    return CMBlockBufferReplaceDataBytes(
                        with: baseAddress,
                        blockBuffer: blockBuffer,
                        offsetIntoDestination: 0,
                        dataLength: bufferSize
                    )
                }
                guard copyStatus == kCMBlockBufferNoErr else { return nil }

                var sampleBuffer: CMSampleBuffer?
                let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    allocator: kCFAllocatorDefault,
                    dataBuffer: blockBuffer,
                    formatDescription: formatDesc,
                    sampleCount: framesPerPacket,
                    presentationTimeStamp: pts,
                    packetDescriptions: nil,
                    sampleBufferOut: &sampleBuffer
                )
                guard sampleStatus == noErr else { return nil }
                return sampleBuffer
            }

            // Host time the next silent packet starts. Each wake feeds every packet the clock
            // says is due, back to back, so the silence is continuous whatever the sleep jitter.
            var next: CMTime?

            while !Task.isCancelled {
                guard let self = self, await self.isStreaming else { break }
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                if await self.silenceIsDue(at: now) {
                    // Start, or restart after real audio or a stall, at the current time.
                    if next.map({ (now - $0).seconds > 0.5 }) ?? true {
                        next = CMTimeConvertScale(now, timescale: CMTimeScale(sampleRate), method: .default)
                    }
                    while let start = next, CMTimeCompare(start, now) <= 0 {
                        if let sampleBuffer = silentBuffer(at: start) {
                            encoder.feed(sampleBuffer)
                        }
                        next = start + packetDuration
                    }
                } else {
                    next = nil
                }
                try? await Task.sleep(for: .milliseconds(Int(interval * 1000)))
            }
        }
        print("🔇 Silent audio generator started (fallback for YouTube)")
    }

    // MARK: - NTDF Streaming Methods

    /// Start NTDF-encrypted streaming to Arkavo
    /// - Parameters:
    ///   - kasURL: KAS URL for key access (e.g., https://platform.arkavo.net)
    ///   - rtmpURL: RTMP server URL (e.g., rtmp://platform.arkavo.net:1935)
    ///   - streamKey: Stream key (e.g., live/test)
    public func startNTDFStreaming(kasURL: URL, rtmpURL: String, streamKey: String) async throws {
        guard !isStoppingStream else {
            throw StreamingError.alreadyStreaming
        }
        let request = ActiveStreamStart.ntdf(kasURL: kasURL, rtmpURL: rtmpURL, streamKey: streamKey)
        if let inFlight = activeStreamStart {
            guard inFlight == request else {
                throw StreamingError.alreadyStreaming
            }
            try await withCheckedThrowingContinuation { continuation in
                streamStartWaiters.append(continuation)
            }
            return
        }
        if isNTDFStreaming || isStreaming {
            guard activeStreamDescriptor == request else {
                throw StreamingError.alreadyStreaming
            }
            print("⚠️ Already streaming")
            return
        }
        streamStartGeneration &+= 1
        let generation = streamStartGeneration
        activeStreamStart = request
        stopRequestedDuringStreamStart = false
        pendingCancelledDestinationIDs.removeAll()
        do {
            try await performStartNTDFStreaming(
                kasURL: kasURL,
                rtmpURL: rtmpURL,
                streamKey: streamKey,
                generation: generation
            )
            activeStreamDescriptor = request
            finishStreamStart(with: .success(()))
        } catch {
            finishStreamStart(with: .failure(error))
            throw error
        }
    }

    private func performStartNTDFStreaming(
        kasURL: URL,
        rtmpURL: String,
        streamKey: String,
        generation: UInt64
    ) async throws {
        if let streamStartHookForTesting {
            await streamStartHookForTesting()
        }
        if isStreamStartCancelled(generation: generation) {
            throw CancellationError()
        }

        print("🔐 Starting NTDF-encrypted stream...")

        // Create and initialize NTDF streaming manager
        let manager = NTDFStreamingManager(kasURL: kasURL)
        try await manager.initialize()
        if isStreamStartCancelled(generation: generation) {
            await manager.disconnect()
            throw CancellationError()
        }

        // Connect to RTMP with encrypted header in metadata
        try await manager.connect(
            rtmpURL: rtmpURL,
            streamKey: streamKey,
            width: videoWidth,
            height: videoHeight,
            framerate: Double(frameRate),
            videoBitrate: Double(videoBitrate),
            audioBitrate: Double(audioBitrate)
        )
        if isStreamStartCancelled(generation: generation) {
            await manager.disconnect()
            throw CancellationError()
        }

        // Create video and audio encoders using the configured quality; clean up manager if setup fails
        let videoEncoder = ArkavoMedia.VideoEncoder(quality: quality.mediaQuality)
        let audioEncoder: ArkavoMedia.AudioEncoder
        do {
            try videoEncoder.start()
            audioEncoder = try ArkavoMedia.AudioEncoder(bitrate: audioBitrate)
        } catch {
            videoEncoder.stop()
            await manager.disconnect()
            throw error
        }

        // NTDF uses its own bounded frame queues matching RTMP's buffering policy
        let (videoStream, ntdfVideoCont) = AsyncStream<EncodedVideoFrame>.makeStream(
            bufferingPolicy: .bufferingNewest(30)
        )
        let (audioStream, ntdfAudioCont) = AsyncStream<EncodedAudioFrame>.makeStream(
            bufferingPolicy: .bufferingNewest(30)
        )
        ntdfVideoContinuation = ntdfVideoCont
        ntdfAudioContinuation = ntdfAudioCont

        videoEncoder.onFrame = { frame in
            ntdfVideoCont.yield(frame)
        }
        audioEncoder.onFrame = { frame in
            ntdfAudioCont.yield(frame)
        }

        ntdfVideoSendTask = Task { [weak manager] in
            var ntdfSentVideoHeader = false
            for await frame in videoStream {
                guard let manager = manager else { break }
                guard !Task.isCancelled else { break }
                do {
                    if !ntdfSentVideoHeader {
                        // Never send P-frames before the AVC sequence header has been sent
                        guard frame.isKeyframe, let formatDesc = frame.formatDescription else {
                            continue
                        }
                        try await manager.sendVideoSequenceHeader(formatDescription: formatDesc)
                        ntdfSentVideoHeader = true
                        print("✅ Sent video sequence header (ONCE)")
                    }
                    try await manager.sendEncryptedVideo(frame: frame)
                } catch is CancellationError {
                    break
                } catch {
                    print("❌ Failed to send encrypted video frame: \(ConsoleOutput.describe(error))")
                }
            }
        }

        ntdfAudioSendTask = Task { [weak manager] in
            var ntdfSentAudioHeader = false
            for await frame in audioStream {
                guard let manager = manager else { break }
                guard !Task.isCancelled else { break }
                do {
                    if !ntdfSentAudioHeader, let formatDesc = frame.formatDescription {
                        var asc = Data()
                        var size: Int = 0
                        if let cookie = CMAudioFormatDescriptionGetMagicCookie(formatDesc, sizeOut: &size), size > 0 {
                            asc = Data(bytes: cookie, count: size)
                        } else {
                            asc = Data([0x11, 0x90])
                        }
                        try await manager.sendAudioSequenceHeader(asc: asc)
                        ntdfSentAudioHeader = true
                        print("✅ Sent audio sequence header (ONCE)")
                    }
                    try await manager.sendEncryptedAudio(frame: frame)
                } catch is CancellationError {
                    break
                } catch {
                    print("❌ Failed to send encrypted audio frame: \(ConsoleOutput.describe(error))")
                }
            }
        }

        streamVideoEncoder = videoEncoder
        streamAudioEncoder = audioEncoder
        ntdfStreamingManager = manager
        isNTDFStreaming = true
        streamStartTime = startTime ?? CMClockGetTime(CMClockGetHostTimeClock())
        streamVideoBase = nil
        lastStreamVideoTime = nil
        lastStreamAudioTimestamp = .zero

        print("✅ NTDF-encrypted stream started")
    }

    // NTDF-specific frame queue state
    private var ntdfVideoContinuation: AsyncStream<EncodedVideoFrame>.Continuation?
    private var ntdfAudioContinuation: AsyncStream<EncodedAudioFrame>.Continuation?
    private var ntdfVideoSendTask: Task<Void, Never>?
    private var ntdfAudioSendTask: Task<Void, Never>?

    /// Stop NTDF streaming
    public func stopNTDFStreaming() async {
        if activeStreamStart != nil {
            stopRequestedDuringStreamStart = true
            streamStartGeneration &+= 1
        }
        guard isNTDFStreaming, let manager = ntdfStreamingManager else { return }

        print("🔐 Stopping NTDF stream...")

        isStoppingStream = true
        defer { isStoppingStream = false }

        // Detach live state synchronously before awaiting manager.disconnect() so a concurrent
        // startNTDFStreaming() never observes stale `isNTDFStreaming == true` during teardown.
        ntdfVideoContinuation?.finish()
        ntdfAudioContinuation?.finish()
        ntdfVideoContinuation = nil
        ntdfAudioContinuation = nil

        ntdfVideoSendTask?.cancel()
        ntdfAudioSendTask?.cancel()
        ntdfVideoSendTask = nil
        ntdfAudioSendTask = nil

        streamVideoEncoder?.stop()
        streamAudioEncoder = nil
        streamVideoEncoder = nil

        ntdfStreamingManager = nil
        isNTDFStreaming = false
        activeStreamDescriptor = nil
        streamStartTime = nil

        await manager.disconnect()

        print("✅ NTDF stream stopped")
    }

    /// Get streaming statistics
    public var streamStatistics: RTMPPublisher.StreamStatistics? {
        get async {
            // Return stats from first active destination
            if let firstDest = streamDestinations.values.first {
                return await firstDest.publisher.statistics
            }
            if let manager = ntdfStreamingManager {
                return await manager.statistics
            }
            return nil
        }
    }

    /// Get statistics for a specific destination
    public func streamStatistics(for id: String) async -> RTMPPublisher.StreamStatistics? {
        guard let dest = streamDestinations[id] else { return nil }
        return await dest.publisher.statistics
    }

    /// IDs of all active streaming destinations
    public var activeDestinationIds: [String] {
        Array(streamDestinations.keys)
    }

    // MARK: - Per-Destination Sequence Header State

    private func shouldSendVideoHeader(for id: String) -> Bool {
        !(streamDestinations[id]?.sentVideoSequenceHeader ?? true)
    }

    private func markVideoHeaderSent(for id: String) {
        streamDestinations[id]?.sentVideoSequenceHeader = true
    }

    private func shouldSendAudioHeader(for id: String) -> Bool {
        !(streamDestinations[id]?.sentAudioSequenceHeader ?? true)
    }

    private func markAudioHeaderSent(for id: String) {
        streamDestinations[id]?.sentAudioSequenceHeader = true
    }

    // MARK: - VTCompressionSession Setup

    // MARK: - AudioConverter Setup (Disabled - using ArkavoMedia encoders)

    // MARK: - Disabled Audio Conversion (Complex, needs better approach)

    /*
    // TODO: Revisit audio streaming with simpler architecture
    // - Consider AVAudioEngine + AVAudioConverter
    // - Or use separate AVAssetWriterInput for streaming
    // - Or use third-party library like FFmpeg

    private func setupAudioConverter() throws {
        // Input format: PCM 48kHz stereo 16-bit (what we receive from AudioRouter)
        var inputFormat = AudioStreamBasicDescription()
        inputFormat.mSampleRate = 48000.0
        inputFormat.mFormatID = kAudioFormatLinearPCM
        inputFormat.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked
        inputFormat.mBytesPerPacket = 4  // 2 channels × 2 bytes (16-bit)
        inputFormat.mFramesPerPacket = 1
        inputFormat.mBytesPerFrame = 4
        inputFormat.mChannelsPerFrame = 2
        inputFormat.mBitsPerChannel = 16

        // Output format: AAC-LC 48kHz stereo
        var outputFormat = AudioStreamBasicDescription()
        outputFormat.mSampleRate = 48000.0
        outputFormat.mFormatID = kAudioFormatMPEG4AAC
        outputFormat.mFormatFlags = UInt32(MPEG4ObjectID.AAC_LC.rawValue)  // AAC-LC
        outputFormat.mBytesPerPacket = 0  // Variable (compressed)
        outputFormat.mFramesPerPacket = 1024  // AAC frame size
        outputFormat.mBytesPerFrame = 0  // Variable
        outputFormat.mChannelsPerFrame = 2
        outputFormat.mBitsPerChannel = 0  // Not applicable for compressed

        // Create AudioConverter
        var converter: AudioConverterRef?
        let status = AudioConverterNew(&inputFormat, &outputFormat, &converter)

        guard status == noErr, let converter = converter else {
            print("❌ Failed to create AudioConverter: \(status)")
            throw RecorderError.encodingFailed
        }

        // Set bitrate
        var bitrate = UInt32(audioBitrate)
        AudioConverterSetProperty(
            converter,
            kAudioConverterEncodeBitRate,
            UInt32(MemoryLayout<UInt32>.size),
            &bitrate
        )

        // Set output data quality to high (forces AAC-LC)
        var quality = kAudioConverterQuality_High
        AudioConverterSetProperty(
            converter,
            kAudioConverterCodecQuality,
            UInt32(MemoryLayout<UInt32>.size),
            &quality
        )

        audioConverter = converter
        audioConverterInputFormat = inputFormat
        audioConverterOutputFormat = outputFormat

        // Extract AudioSpecificConfig from the converter
        var asc = Data()
        var ascSize: UInt32 = 0
        AudioConverterGetPropertyInfo(converter, kAudioConverterCompressionMagicCookie, &ascSize, nil)

        if ascSize > 0 {
            var cookieData = [UInt8](repeating: 0, count: Int(ascSize))
            AudioConverterGetProperty(converter, kAudioConverterCompressionMagicCookie, &ascSize, &cookieData)
            asc = Data(cookieData)
            print("🎵 AudioConverter magic cookie (AudioSpecificConfig): \(asc.map { String(format: "%02x", $0) }.joined(separator: " "))")
        }

        print("✅ AudioConverter created: PCM 48kHz stereo → AAC-LC 48kHz stereo, bitrate=\(audioBitrate/1000)kbps")
    }

    /// Convert PCM CMSampleBuffer to AAC CMSampleBuffer for streaming
    private func convertPCMToAAC(_ pcmSampleBuffer: CMSampleBuffer) throws -> CMSampleBuffer {
        guard let converter = audioConverter else {
            throw RecorderError.encodingFailed
        }

        // Extract PCM data from input sample buffer
        guard let dataBuffer = CMSampleBufferGetDataBuffer(pcmSampleBuffer) else {
            throw RecorderError.encodingFailed
        }

        var length: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &length,
            dataPointerOut: &dataPointer
        )

        guard status == kCMBlockBufferNoErr, let pcmData = dataPointer else {
            throw RecorderError.encodingFailed
        }

        // AAC output buffer (allocate max size)
        let maxOutputSize = 2048  // Max AAC frame size
        var outputData = Data(count: maxOutputSize)
        var outputDataSize = UInt32(maxOutputSize)

        // Create audio buffer list for output
        var outputBuffer = AudioBuffer()
        outputBuffer.mNumberChannels = 2
        outputBuffer.mDataByteSize = outputDataSize
        outputData.withUnsafeMutableBytes { ptr in
            outputBuffer.mData = ptr.baseAddress
        }

        var outputBufferList = AudioBufferList()
        outputBufferList.mNumberBuffers = 1
        outputBufferList.mBuffers = outputBuffer

        // Create input data context for callback
        let inputDataPtr = UnsafeMutableRawPointer(mutating: pcmData)
        var inputDataSize = UInt32(length)

        var contextTuple = (inputDataPtr, inputDataSize)

        // Convert PCM to AAC
        let convertStatus = withUnsafeMutablePointer(to: &contextTuple) { contextPtr in
            AudioConverterFillComplexBuffer(
                converter,
                { (inConverter, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData) -> OSStatus in
                    guard let userData = inUserData else { return -1 }
                    let context = userData.assumingMemoryBound(to: (UnsafeMutableRawPointer, UInt32).self).pointee

                    // For stereo 16-bit PCM: 2 channels × 2 bytes = 4 bytes per packet
                    let bytesPerPacket: UInt32 = 4
                    let availablePackets = context.1 / bytesPerPacket

                    // Provide minimum of requested vs available
                    let packetsToProvide = min(ioNumberDataPackets.pointee, availablePackets)

                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mData = context.0
                    ioData.pointee.mBuffers.mDataByteSize = packetsToProvide * bytesPerPacket
                    ioData.pointee.mBuffers.mNumberChannels = 2

                    // CRITICAL: Report actual packet count provided
                    ioNumberDataPackets.pointee = packetsToProvide

                    return noErr
                },
                contextPtr,
                &outputDataSize,
                &outputBufferList,
                nil
            )
        }

        guard convertStatus == noErr else {
            print("❌ Audio conversion failed: \(convertStatus)")
            throw RecorderError.encodingFailed
        }

        // Trim output data to actual size
        outputData = outputData.prefix(Int(outputDataSize))

        // Create CMSampleBuffer with AAC data
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: outputData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: outputData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )

        guard createStatus == kCMBlockBufferNoErr, let blockBuffer = blockBuffer else {
            throw RecorderError.encodingFailed
        }

        // Copy AAC data into block buffer
        outputData.withUnsafeBytes { ptr in
            CMBlockBufferReplaceDataBytes(
                with: ptr.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: outputData.count
            )
        }

        // Create format description for AAC
        var formatDesc: CMAudioFormatDescription?
        guard let outputFormat = audioConverterOutputFormat else {
            throw RecorderError.encodingFailed
        }

        var asbd = outputFormat
        let formatStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )

        guard formatStatus == noErr, let formatDesc = formatDesc else {
            throw RecorderError.encodingFailed
        }

        // Create sample buffer with AAC data
        var sampleBuffer: CMSampleBuffer?
        var timingInfo = CMSampleTimingInfo()
        timingInfo.presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(pcmSampleBuffer)
        timingInfo.decodeTimeStamp = CMSampleBufferGetDecodeTimeStamp(pcmSampleBuffer)
        timingInfo.duration = CMSampleBufferGetDuration(pcmSampleBuffer)

        let sampleStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )

        guard sampleStatus == noErr, let sampleBuffer = sampleBuffer else {
            throw RecorderError.encodingFailed
        }

        return sampleBuffer
    }
    */

}


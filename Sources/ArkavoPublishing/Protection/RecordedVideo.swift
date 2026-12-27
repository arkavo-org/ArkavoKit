import AVFoundation
import CryptoKit
import Dispatch
import Foundation

/// The digest of a recording's video, which ties a finished analysis to the file it was made of. ArkavoMediaKit's
/// `FMP4RecordingProtectionService.protectVideo` takes it as `expectedVideoDigest`, hashes the samples it encrypts as it
/// reads them, and refuses any other video.
///
/// It is the value of ArkavoMediaKit's `RecordingVideoDigest`, whose documentation has the format: SHA-256 over what
/// decides how the one H.264 track is shown (its id, timescale, size, transform, parameter sets and edits), then every
/// compressed sample with its times. That type came with ArkavoMediaKit 0.9.0, and this package builds with 0.8.0 too.
/// The tests hold this one to digests that type wrote.
///
/// The system's analysis reads the file by itself and gives out none of its bytes, so the digest takes a read of its
/// own: the compressed samples, once, with nothing decoded.
enum RecordedVideo {
    /// The file has no digest: it is no movie, it has not exactly one video track in one H.264 format, or its video ends
    /// early. Reading it again gives the same.
    struct Unreadable: Error {}

    /// The digest of the video at `url`, 32 bytes. A cancelled task ends the read with `CancellationError`. Any error but
    /// `Unreadable` is the read's own, and says nothing about the file.
    ///
    /// The read runs on a queue of its own. `AVAssetReaderOutput.Provider.next()` blocks its thread until the reader has a
    /// sample, and the reader takes a thread of the cooperative pool to make one. On the pool, as many digests at once as it
    /// has threads would all wait, and none would end. A global queue gets no thread either while the pool's all wait.
    static func digest(of url: URL) async throws -> Data {
        try await withTaskExecutorPreference(DispatchQueue(label: "ArkavoPublishing.RecordedVideo")) {
            try await read(url)
        }
    }

    /// `@concurrent`, so it runs on the queue `digest(of:)` prefers, whichever actor that is called on.
    @concurrent
    private static func read(_ url: URL) async throws -> Data {
        let asset = AVURLAsset(url: url)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .video)
        } catch let error as AVError where error.code == .fileFormatNotRecognized || error.code == .fileFailedToParse {
            throw Unreadable()
        }
        guard tracks.count == 1, let track = tracks.first else { throw Unreadable() }
        let (formats, segments, sampleBytes) = try await track.load(.formatDescriptions, .segments, .totalSampleDataLength)
        let (timescale, size, transform) = try await track.load(.naturalTimeScale, .naturalSize, .preferredTransform)
        guard formats.count == 1, let format = formats.first, let sets = ParameterSets(of: format) else {
            throw Unreadable()
        }

        var digest = Digest()
        digest.add(track.trackID)
        digest.add(timescale)
        for value in [size.width, size.height, transform.a, transform.b, transform.c, transform.d,
                      transform.tx, transform.ty] {
            digest.add(value == 0 ? 0 : Double(value).bitPattern)
        }
        digest.add(CMFormatDescriptionGetMediaSubType(format))
        digest.add(UInt8(sets.nalLengthSize))
        for list in [sets.sps, sets.pps] {
            digest.add(UInt32(list.count))
            for set in list {
                digest.add(UInt32(set.count))
                digest.add(set)
            }
        }
        digest.add(UInt32(segments.count))
        for segment in segments {
            digest.add(UInt8(segment.isEmpty ? 1 : 0))
            let (source, target) = (segment.timeMapping.source, segment.timeMapping.target)
            for time in [source.start, source.duration, target.start, target.duration] { digest.add(time) }
        }

        let reader = try AVAssetReader(asset: asset)
        let samples = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: nil))
        try reader.start()
        defer { reader.cancelReading() }
        var (count, bytesRead, readEnd) = (UInt64(0), Int64(0), CMTime.zero)
        while let ready = try await samples.next() {
            try Task.checkCancellation()
            try autoreleasepool {
                try ready.withUnsafeSampleBuffer { buffer in
                    // One without data holds no sample: the reader marks edits with them.
                    guard let data = CMSampleBufferGetDataBuffer(buffer) else { return }
                    guard CMSampleBufferGetNumSamples(buffer) == 1 else { throw Unreadable() }
                    let (presentation, duration) = (buffer.presentationTimeStamp, buffer.duration)
                    digest.add(UInt8(1))
                    for time in [presentation, buffer.decodeTimeStamp, duration] { digest.add(time) }
                    digest.add(UInt8(isSync(buffer) ? 1 : 0))
                    let bytes = try data.dataBytes()
                    digest.add(UInt64(bytes.count))
                    digest.add(bytes)
                    count += 1
                    bytesRead += Int64(bytes.count)
                    if presentation.isNumeric, duration.isNumeric { readEnd = max(readEnd, presentation + duration) }
                }
            }
        }
        try Task.checkCancellation()
        // The read of a file that was cut off can complete too. A whole one took every sample byte, or reached the end of
        // the last edit's media.
        let mediaEnd = segments.last { !$0.isEmpty }?.timeMapping.source.end ?? .zero
        guard reader.status == .completed, count > 0, bytesRead == sampleBytes || readEnd >= mediaEnd else {
            throw reader.error ?? Unreadable()
        }
        digest.add(UInt8(0))
        digest.add(count)
        return digest.value
    }

    /// Whether a sample is a sync sample, as one without the `NotSync` attachment is.
    private static func isSync(_ buffer: CMSampleBuffer) -> Bool {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
        return attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
    }

    /// The SPS and PPS of an H.264 format, from its `avcC` record; nil for any other format.
    private struct ParameterSets {
        let nalLengthSize: Int
        let sps: [Data]
        let pps: [Data]

        init?(of format: CMFormatDescription) {
            guard let extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any],
                  let atoms = extensions["SampleDescriptionExtensionAtoms"] as? [String: Any],
                  let record = atoms["avcC"] as? Data else { return nil }
            // Version, profile, compatibility and level, a byte each; the size of a NAL unit's length less one, in two
            // bits; the number of SPS, in five bits, and the sets; the number of PPS, in eight, and the sets. Each set
            // follows its 16-bit length.
            let bytes = [UInt8](record)
            guard bytes.count >= 8 else { return nil }
            nalLengthSize = Int(bytes[4] & 0x03) + 1
            var offset = 5
            func sets(countBits: UInt8) -> [Data] {
                guard offset < bytes.count else { return [] }
                let count = bytes[offset] & countBits
                offset += 1
                var sets: [Data] = []
                for _ in 0 ..< count {
                    guard offset + 2 <= bytes.count else { break }
                    let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
                    offset += 2
                    guard offset + length <= bytes.count else { break }
                    sets.append(Data(bytes[offset ..< offset + length]))
                    offset += length
                }
                return sets
            }
            sps = sets(countBits: 0x1F)
            pps = sets(countBits: 0xFF)
            guard !sps.isEmpty else { return nil }
        }
    }

    /// SHA-256 over big-endian fields.
    private struct Digest {
        private var hasher = SHA256()

        init() { add(Data("arkavo:recording-video-digest:1\n".utf8)) }

        var value: Data { Data(hasher.finalize()) }

        mutating func add(_ bytes: Data) { hasher.update(data: bytes) }

        mutating func add(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.bigEndian) { hasher.update(bufferPointer: $0) }
        }

        /// The value and the timescale in lowest terms, so equal times are equal bytes; 0/0 for one that isn't numeric.
        mutating func add(_ time: CMTime) {
            guard time.isNumeric, time.timescale > 0 else {
                add(Int64(0))
                add(Int32(0))
                return
            }
            var (divisor, rest) = (Int64(time.timescale), time.value % Int64(time.timescale))
            while rest != 0 { (divisor, rest) = (rest, divisor % rest) }
            divisor = abs(divisor)
            add(time.value / divisor)
            add(Int32(Int64(time.timescale) / divisor))
        }
    }
}

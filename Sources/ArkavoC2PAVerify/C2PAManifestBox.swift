import Foundation

/// The C2PA manifest box for ISO BMFF files (MOV, MP4, M4A): a top-level
/// `uuid` box with the C2PA extended type whose payload is the JUMBF manifest store.
public enum C2PAManifestBox: Sendable {
    public static let c2paUUID = Data([
        0xD8, 0xFE, 0xC3, 0xD6, 0x1B, 0x0E, 0x48, 0x3C,
        0x92, 0x97, 0x58, 0x28, 0x87, 0x7E, 0xC4, 0x81,
    ])

    /// size + `uuid` + extended type + version/flags + "manifest\0" + merkle offset
    public static let headerSize = 4 + 4 + 16 + 4 + 9 + 8

    /// Largest box the signer writes. A signed manifest with its certificate chain and
    /// timestamp is about 20 KiB; a size from the server beyond this is refused rather
    /// than shifting the media by it.
    public static let maxSize = 1024 * 1024

    /// A box of `size` bytes (default: just large enough). The spec (A.5.3) allows
    /// unused zero padding after the manifest store inside the box.
    public static func make(jumbf: Data, size: Int? = nil) -> Data {
        let size = size ?? headerSize + jumbf.count
        precondition(size >= headerSize + jumbf.count, "manifest larger than its box")
        var box = Data(capacity: size)
        withUnsafeBytes(of: UInt32(size).bigEndian) { box.append(contentsOf: $0) }
        box.append(contentsOf: Array("uuid".utf8))
        box.append(c2paUUID)
        box.append(contentsOf: [0, 0, 0, 0])
        box.append(contentsOf: Array("manifest".utf8) + [0])
        box.append(contentsOf: [UInt8](repeating: 0, count: 8))
        box.append(jumbf)
        box.append(Data(count: size - box.count))
        return box
    }

    /// A C2PA manifest store is one JUMBF superbox (`jumb`) spanning the whole manifest.
    public static func isManifestStore(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(16))
        guard bytes.count >= 8, bytes[4..<8].elementsEqual("jumb".utf8) else { return false }
        var size = bytes[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        if size == 1 {
            guard bytes.count == 16 else { return false }
            size = bytes[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard size >= 16 else { return false }
        } else {
            guard size >= 8 else { return false }
        }
        return size == UInt64(data.count)
    }
}

/// Top-level box of an ISO BMFF file.
public struct BMFFBox: Equatable, Sendable {
    public let type: String
    public let offset: UInt64
    /// 0 means the box runs to the end of the file
    public let size: UInt64
    /// Extended type of a `uuid` box
    public let userType: Data?

    public init(type: String, offset: UInt64, size: UInt64, userType: Data?) {
        self.type = type
        self.offset = offset
        self.size = size
        self.userType = userType
    }

    public var isC2PAManifest: Bool {
        type == "uuid" && userType == C2PAManifestBox.c2paUUID
    }

    /// The top-level boxes of a file, read up to the first one that doesn't parse.
    public struct Scan: Sendable {
        public let boxes: [BMFFBox]
        public let fileSize: UInt64
        /// Whether the boxes run exactly to the end of the file
        public let isComplete: Bool

        public init(boxes: [BMFFBox], fileSize: UInt64, isComplete: Bool) {
            self.boxes = boxes
            self.fileSize = fileSize
            self.isComplete = isComplete
        }
    }

    /// Reads the top-level box headers. Returns nil when the file does not parse
    /// as a sequence of boxes that ends exactly at end of file.
    public static func topLevelBoxes(in url: URL) throws -> [BMFFBox]? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let scan = try scan(handle)
        return scan.isComplete ? scan.boxes : nil
    }

    /// Reads the top-level box headers through `handle`, keeping the boxes before any
    /// damage, so a damaged file still shows what it held.
    public static func scan(_ handle: FileHandle) throws -> Scan {
        let fileSize = try handle.seekToEnd()

        var boxes: [BMFFBox] = []
        var offset: UInt64 = 0
        let damaged = { Scan(boxes: boxes, fileSize: fileSize, isComplete: false) }
        while offset < fileSize {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 8), header.count == 8 else { return damaged() }
            let rawSize = header.bigEndianUInt32(at: 0)
            var size = UInt64(rawSize)
            guard let type = String(bytes: header[4..<8], encoding: .ascii) else { return damaged() }
            var headerLength: UInt64 = 8
            if rawSize == 1 {
                guard let large = try handle.read(upToCount: 8), large.count == 8 else { return damaged() }
                size = large.bigEndianUInt64(at: 0)
                headerLength = 16
            }
            var userType: Data?
            if type == "uuid" {
                guard let extended = try handle.read(upToCount: 16), extended.count == 16 else { return damaged() }
                userType = extended
                headerLength += 16
            }
            if rawSize == 0 {
                boxes.append(BMFFBox(type: type, offset: offset, size: 0, userType: userType))
                return Scan(boxes: boxes, fileSize: fileSize, isComplete: true)
            }
            guard size >= headerLength, size <= fileSize - offset else { return damaged() }
            boxes.append(BMFFBox(type: type, offset: offset, size: size, userType: userType))
            offset += size
        }
        return Scan(boxes: boxes, fileSize: fileSize, isComplete: true)
    }
}

private extension Data {
    func bigEndianUInt32(at index: Int) -> UInt32 {
        self[startIndex + index..<startIndex + index + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    func bigEndianUInt64(at index: Int) -> UInt64 {
        self[startIndex + index..<startIndex + index + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }
}

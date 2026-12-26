import Foundation

/// The segments of one JPEG file (ITU-T T.81), walked marker by marker from the first byte to the end-of-image marker.
/// Nothing is decoded: the frame's size comes from its header, and entropy-coded data is only searched for the marker
/// that ends it.
///
/// The walk refuses what an `EmbeddedImage` may not be:
/// - `.notJPEG`: the bytes don't start with SOI (`FF D8`).
/// - `.unsupportedFrame`: anything but one 8-bit frame of 1 or 3 components, baseline, extended sequential or
///   progressive with Huffman coding (SOF0, SOF1, SOF2). Arithmetic-coded, lossless and hierarchical frames, a second
///   frame, and a DNL segment, which can change the frame's height, are refused.
/// - `.tooManyScans`: more than `maxScans`. A progressive decoder may go over the whole picture once for each scan, and a
///   scan can take as little as 10 bytes, so the limit on the file's size doesn't bound that work.
/// - `.malformedJPEG`: a segment that runs past the end, a missing frame or EOI, a zero width or height, a marker that has
///   no place there, a table that is not exactly one or that a scan needs and the file doesn't have, a quantization table
///   that changes after a scan used it (`Definitions`), two `Adobe` headers with different color transforms, or scans that don't make up one
///   picture (`Progress`).
///
/// It lists, without refusing, what may not stay in an embedded image and can go without changing the picture:
/// - Every APPn segment off the allow-list and every comment. The list is two segments of a fixed size, one of each:
///   - APP0 `JFIF`: a payload of exactly 14 bytes whose thumbnail is 0 by 0. A thumbnail can show the picture before it was
///     cropped, or carry metadata of its own, so `JFXX`, which exists to hold one, is not allowed.
///   - APP14 `Adobe`: a payload of exactly 12 bytes, which says how the components are to be read.
///
///   APP2 color profiles are not allowed: one can name a display, its owner or a date in free text.
/// - Every table and restart interval that no scan uses, and a quantization table repeated after one used it.
/// - Fill bytes, the `FF`s that may stand before a marker, and any bytes after EOI.
///
/// Restart markers are allowed, and are not checked against the restart interval.
struct JPEGSegments {
    /// About ten times what a progressive encoder usually writes for a color picture.
    static let maxScans = 100

    let width: Int
    let height: Int
    /// What may not stay, in order.
    let disallowed: [Disallowed]
    /// The offset after EOI.
    let end: Int

    struct Disallowed {
        /// The fill bytes, or a segment from its marker to its last byte.
        let range: Range<Int>
        /// The segment that may stand in its place: the header of a JFIF or Adobe segment that holds more, the tables of a
        /// segment that are used, and nothing for any other.
        let replacement: [UInt8]
    }

    init(_ bytes: [UInt8]) throws(EmbeddedImageError) {
        guard bytes.starts(with: [0xFF, 0xD8]) else { throw .notJPEG }
        var frame: Frame?
        var progress = Progress()
        var definitions = Definitions()
        var headers: [UInt8: [UInt8]] = [:]
        var disallowed: [Disallowed] = []
        var scans = 0
        var index = 2
        while true {
            guard let marker = Self.marker(in: bytes, at: &index, fill: &disallowed) else { throw .malformedJPEG }
            if marker == 0xD9 { break }
            // Every other marker that may stand here starts a segment: two bytes of length, which count themselves.
            let start = index - 2
            guard bytes.count - index >= 2 else { throw .malformedJPEG }
            let length = Int(bytes[index]) << 8 | Int(bytes[index + 1])
            guard length >= 2, bytes.count - index >= length else { throw .malformedJPEG }
            let payload = bytes[index + 2..<index + length]
            index += length
            switch marker {
            case 0xC0, 0xC1, 0xC2:
                guard frame == nil else { throw .unsupportedFrame }
                frame = try Frame(payload, isProgressive: marker == 0xC2)
            // Lossless, hierarchical and arithmetic-coded frames, arithmetic conditioning, DNL, DHP and EXP.
            case 0xC3, 0xC5...0xC7, 0xC9...0xCF, 0xDC, 0xDE, 0xDF: throw .unsupportedFrame
            case 0xC4: try definitions.addHuffmanTables(payload, segment: start..<index)
            case 0xDB: try definitions.addQuantizationTables(payload, segment: start..<index)
            case 0xDD: try definitions.addRestartInterval(payload, segment: start..<index)
            case 0xDA:
                guard let frame else { throw .malformedJPEG }
                scans += 1
                guard scans <= Self.maxScans else { throw .tooManyScans }
                let scan = try Scan(payload, of: frame)
                try progress.add(scan, of: frame)
                try definitions.use(by: scan, of: frame)
                guard Self.skipScan(in: bytes, from: &index, fill: &disallowed) else { throw .malformedJPEG }
            case 0xE0...0xEF, 0xFE:
                var header = Self.header(marker, payload)
                if let first = headers[marker] {
                    // Decoders that follow the last `Adobe` would draw other colors once it is gone.
                    guard marker != 0xEE || header.isEmpty || header.last == first.last else { throw .malformedJPEG }
                    header = []
                } else if !header.isEmpty {
                    headers[marker] = header
                }
                if !payload.elementsEqual(header) || header.isEmpty {
                    disallowed.append(Disallowed(range: start..<index, replacement: Self.segment(marker, header)))
                }
            default: throw .malformedJPEG
            }
        }
        guard let frame, progress.coversEveryComponent(of: frame) else { throw .malformedJPEG }
        width = frame.width
        height = frame.height
        end = index
        self.disallowed = (disallowed + definitions.unused(in: bytes)).sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// A segment of `payload`, or nothing without one.
    private static func segment(_ marker: UInt8, _ payload: [UInt8]) -> [UInt8] {
        let length = payload.count + 2
        return payload.isEmpty ? [] : [0xFF, marker, UInt8(length >> 8), UInt8(length & 0xFF)] + payload
    }

    /// What may stay of an application segment or a comment: 14 bytes of an APP0 `JFIF`, the identifier, the version, the
    /// units and the two densities, then a thumbnail of 0 by 0 pixels; 12 bytes of an APP14 `Adobe`, the identifier, the
    /// version, two sets of flags and the color transform; and nothing of any other.
    private static func header(_ marker: UInt8, _ payload: ArraySlice<UInt8>) -> [UInt8] {
        switch marker {
        case 0xE0 where payload.count >= 14 && payload.starts(with: "JFIF\0".utf8): payload.prefix(12) + [0, 0]
        case 0xEE where payload.count >= 12 && payload.starts(with: "Adobe".utf8): Array(payload.prefix(12))
        default: []
        }
    }

    /// The marker at `index`, which moves past it: `FF`, any number of `FF` fill bytes before that, and the marker's code.
    private static func marker(in bytes: [UInt8], at index: inout Int, fill: inout [Disallowed]) -> UInt8? {
        let start = index
        while index < bytes.count, bytes[index] == 0xFF { index += 1 }
        guard index > start, index < bytes.count else { return nil }
        if index - start > 1 { fill.append(Disallowed(range: start..<index - 1, replacement: [])) }
        defer { index += 1 }
        return bytes[index]
    }

    /// Moves `index` over entropy-coded data to the marker that ends it. A stuffed `FF 00` and the restart markers are
    /// part of the data. False when the data has no end.
    private static func skipScan(in bytes: [UInt8], from index: inout Int, fill: inout [Disallowed]) -> Bool {
        while let start = bytes[index...].firstIndex(of: 0xFF) {
            index = start
            var filled: [Disallowed] = []
            guard let marker = marker(in: bytes, at: &index, fill: &filled) else { return false }
            let isStuffing = marker == 0x00 && index == start + 2
            guard isStuffing || (0xD0...0xD7).contains(marker) else {
                index = start
                return true
            }
            fill += filled
        }
        return false
    }
}

// MARK: - The picture

extension JPEGSegments {
    fileprivate struct Frame {
        struct Component {
            let id: UInt8
            let quantizationTable: UInt8
        }

        let isProgressive: Bool
        let width: Int
        let height: Int
        let components: [Component]

        /// Sample precision, height, width, the number of components, then three bytes for each: its identifier, which no
        /// other has, its sampling factors, 1–4 each, and its quantization table.
        init(_ payload: ArraySlice<UInt8>, isProgressive: Bool) throws(EmbeddedImageError) {
            let fields = Array(payload)
            guard fields.count >= 6 else { throw .malformedJPEG }
            let count = Int(fields[5])
            guard fields[0] == 8, count == 1 || count == 3 else { throw .unsupportedFrame }
            self.isProgressive = isProgressive
            height = Int(fields[1]) << 8 | Int(fields[2])
            width = Int(fields[3]) << 8 | Int(fields[4])
            guard fields.count == 6 + 3 * count, width > 0, height > 0 else { throw .malformedJPEG }
            var components: [Component] = []
            for index in stride(from: 6, to: fields.count, by: 3) {
                let id = fields[index], sampling = fields[index + 1], table = fields[index + 2]
                guard !components.contains(where: { $0.id == id }), (1...4).contains(sampling >> 4),
                      (1...4).contains(sampling & 0x0F), table < 4 else { throw .malformedJPEG }
                components.append(Component(id: id, quantizationTable: table))
            }
            self.components = components
        }
    }

    /// The header of one scan: which components it codes, with which tables, and which part of their coefficients.
    fileprivate struct Scan {
        struct Component {
            /// The position in the frame.
            let index: Int
            let dcTable: UInt8
            let acTable: UInt8
        }

        let components: [Component]
        /// The first and last coefficient, in zigzag order. 0 is the DC coefficient, the average of a block.
        let first: Int
        let last: Int
        /// The bit positions down to which the coefficients were sent before, or 0 in their first scan, and are now.
        let high: UInt8
        let low: UInt8

        /// The number of components, two bytes for each, and three for the part. The components are different ones of the
        /// frame, in its order.
        init(_ payload: ArraySlice<UInt8>, of frame: Frame) throws(EmbeddedImageError) {
            let fields = Array(payload)
            guard let count = fields.first.map(Int.init), count > 0, fields.count == 4 + 2 * count else { throw .malformedJPEG }
            var components: [Component] = []
            for index in stride(from: 1, to: 1 + 2 * count, by: 2) {
                let dcTable = fields[index + 1] >> 4, acTable = fields[index + 1] & 0x0F
                guard let position = frame.components.firstIndex(where: { $0.id == fields[index] }),
                      position > components.last?.index ?? -1, dcTable < 4, acTable < 4 else { throw .malformedJPEG }
                components.append(Component(index: position, dcTable: dcTable, acTable: acTable))
            }
            self.components = components
            first = Int(fields[fields.count - 3])
            last = Int(fields[fields.count - 2])
            high = fields[fields.count - 1] >> 4
            low = fields[fields.count - 1] & 0x0F
        }
    }

    /// Which coefficients the scans have sent so far. Every bit of every coefficient is sent at most once, so a file can't
    /// hold a second picture that a decoder overwrites, or stops before.
    ///
    /// - Sequential: each component is in exactly one scan, which sends all 64 coefficients whole.
    /// - Progressive: a scan sends the DC coefficients of any components, or a range of the AC coefficients of one component
    ///   whose DC coefficients were sent before. A coefficient's first scan has a `high` of 0; each later one has as its
    ///   `high` the `low` of the one before, and goes one bit further. `low` is at most 13.
    fileprivate struct Progress {
        /// For each component, by its position in the frame, the bit position down to which each coefficient was sent.
        private var sent: [Int: [UInt8?]] = [:]

        mutating func add(_ scan: Scan, of frame: Frame) throws(EmbeddedImageError) {
            if frame.isProgressive {
                let isDC = scan.first == 0
                guard isDC ? scan.last == 0 : scan.first <= scan.last && scan.last < 64 && scan.components.count == 1,
                      scan.low <= 13, scan.high == 0 || scan.high == scan.low + 1 else { throw .malformedJPEG }
            } else {
                guard scan.first == 0, scan.last == 63, scan.high == 0, scan.low == 0 else { throw .malformedJPEG }
            }
            for component in scan.components {
                var coefficients = sent[component.index] ?? Array(repeating: nil, count: 64)
                guard scan.first == 0 || coefficients[0] != nil else { throw .malformedJPEG }
                for coefficient in scan.first...scan.last {
                    guard coefficients[coefficient] == (scan.high == 0 ? nil : scan.high) else { throw .malformedJPEG }
                    coefficients[coefficient] = scan.low
                }
                sent[component.index] = coefficients
            }
        }

        /// The first scan of a component always has its DC coefficients.
        func coversEveryComponent(of frame: Frame) -> Bool {
            sent.count == frame.components.count
        }
    }
}

// MARK: - Tables

extension JPEGSegments {
    /// The tables and restart intervals of the file, and which of them the scans use. One stands until the next in its slot.
    ///
    /// A quantization table that a scan has used stays for good, since decoders differ in which one they take for the rest of
    /// a component's scans: another table in its slot is `.malformedJPEG`, and the same one again, byte for byte, is as unused
    /// as one that no scan names. A Huffman table is read anew for each scan by every decoder, and encoders write one before
    /// each, so any that a scan uses may stand, the same as the last or not.
    fileprivate struct Definitions {
        enum Slot: Hashable {
            case quantization(UInt8), huffmanDC(UInt8), huffmanAC(UInt8), restartInterval
        }

        private struct Definition {
            /// The segment that holds it, from its marker, and its own bytes there.
            let segment: Range<Int>
            let content: ArraySlice<UInt8>
            var isUsed = false
        }

        private var all: [Definition] = []
        /// The position in `all` of what stands in each slot.
        private var current: [Slot: Int] = [:]

        private mutating func define(_ slot: Slot, _ content: ArraySlice<UInt8>, segment: Range<Int>) {
            current[slot] = all.count
            all.append(Definition(segment: segment, content: content))
        }

        /// One or more tables: 0 for 8-bit or 1 for 16-bit values, a slot of 0–3, then 64 values, none of them 0, which would
        /// leave a coefficient out of the picture.
        mutating func addQuantizationTables(_ payload: ArraySlice<UInt8>, segment: Range<Int>) throws(EmbeddedImageError) {
            guard !payload.isEmpty else { throw .malformedJPEG }
            var index = payload.startIndex
            while index < payload.endIndex {
                let is16Bit = payload[index] >> 4 == 1, slot = Slot.quantization(payload[index] & 0x0F)
                let end = index + 1 + (is16Bit ? 128 : 64)
                guard payload[index] >> 4 <= 1, payload[index] & 0x0F < 4, end <= payload.endIndex else { throw .malformedJPEG }
                let values = payload[index + 1..<end]
                let hasZero = is16Bit
                    ? stride(from: values.startIndex, to: end, by: 2).contains { values[$0] == 0 && values[$0 + 1] == 0 }
                    : values.contains(0)
                guard !hasZero else { throw .malformedJPEG }
                let table = payload[index..<end]
                if let standing = current[slot].map({ all[$0] }), standing.isUsed {
                    guard table == standing.content else { throw .malformedJPEG }
                    // Not in its slot, so no scan ever uses it.
                    all.append(Definition(segment: segment, content: table))
                } else {
                    define(slot, table, segment: segment)
                }
                index = end
            }
        }

        /// One or more tables: 0 for DC or 1 for AC, a slot of 0–3, how many codes there are of each length from 1 to 16
        /// bits, then one symbol for each code.
        mutating func addHuffmanTables(_ payload: ArraySlice<UInt8>, segment: Range<Int>) throws(EmbeddedImageError) {
            guard !payload.isEmpty else { throw .malformedJPEG }
            var index = payload.startIndex
            while index < payload.endIndex {
                let isDC = payload[index] >> 4 == 0, slot = payload[index] & 0x0F
                guard payload[index] >> 4 <= 1, slot < 4, payload.endIndex - index > 17 else { throw .malformedJPEG }
                let counts = payload[index + 1..<index + 17].map(Int.init)
                let end = index + 17 + counts.reduce(0, +)
                guard end <= payload.endIndex, Self.isHuffmanCode(counts, symbols: payload[index + 17..<end], isDC: isDC) else {
                    throw .malformedJPEG
                }
                define(isDC ? .huffmanDC(slot) : .huffmanAC(slot), payload[index..<end], segment: segment)
                index = end
            }
        }

        /// Whether there are as many codes as `counts` says, none of them all ones, and each has a symbol of its own. A DC
        /// symbol is a number of bits, at most 15.
        private static func isHuffmanCode(_ counts: [Int], symbols: ArraySlice<UInt8>, isDC: Bool) -> Bool {
            guard !symbols.isEmpty, Set(symbols).count == symbols.count, !isDC || symbols.allSatisfy({ $0 <= 15 }) else {
                return false
            }
            var code = 0
            for (index, count) in counts.enumerated() {
                code = code * 2 + count
                guard code < 1 << (index + 1) else { return false }
            }
            return true
        }

        mutating func addRestartInterval(_ payload: ArraySlice<UInt8>, segment: Range<Int>) throws(EmbeddedImageError) {
            guard payload.count == 2 else { throw .malformedJPEG }
            define(.restartInterval, payload, segment: segment)
        }

        /// Marks what a scan uses, and refuses one whose tables are not there: decoders differ in what they do without. The
        /// scan that refines DC coefficients uses no Huffman table, and in a progressive frame every other uses one kind.
        mutating func use(by scan: Scan, of frame: Frame) throws(EmbeddedImageError) {
            if let index = current[.restartInterval] { all[index].isUsed = true }
            for component in scan.components {
                var slots = [Slot.quantization(frame.components[component.index].quantizationTable)]
                if scan.first == 0, scan.high == 0 { slots.append(.huffmanDC(component.dcTable)) }
                if scan.last > 0 { slots.append(.huffmanAC(component.acTable)) }
                for slot in slots {
                    guard let index = current[slot] else { throw .malformedJPEG }
                    all[index].isUsed = true
                }
            }
        }

        /// The segments that hold a definition no scan uses, to be replaced by the rest of them.
        func unused(in bytes: [UInt8]) -> [Disallowed] {
            Dictionary(grouping: all, by: \.segment).compactMap { segment, definitions in
                guard definitions.contains(where: { !$0.isUsed }) else { return nil }
                let used = definitions.filter(\.isUsed).flatMap(\.content)
                return Disallowed(range: segment, replacement: JPEGSegments.segment(bytes[segment.lowerBound + 1], used))
            }
        }
    }
}

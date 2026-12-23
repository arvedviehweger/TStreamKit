import Foundation

/// Decodes DVB subtitles (ETSI EN 300 743) of one page into cues.
///
/// Written here rather than taken from libavcodec, whose build ships without
/// the decoder: adding it would mean rebuilding every framework slice for a
/// format that fits in one file.
///
/// Not supported: objects sent as characters instead of pixels, and the
/// zlib-coded objects of the 2017 revision. Neither is in use on air.
final class DVBSubtitleDecoder {
    private let track: Int
    private let compositionPage: UInt16
    private let ancillaryPage: UInt16

    private struct PlacedObject { let id: UInt16; let x: Int; let y: Int }
    private struct Region {
        var width: Int
        var height: Int
        var depth: Int
        var clut: UInt8
        var pixels: [UInt8]
        var objects: [PlacedObject] = []
    }
    /// Premultiplied RGBA per depth.
    fileprivate struct CLUT {
        var two = CLUT.defaultTwo
        var four = CLUT.defaultFour
        var eight = CLUT.defaultEight

        func palette(depth: Int) -> [UInt32] { depth == 2 ? two : depth == 4 ? four : eight }
    }

    private var regions: [UInt8: Region] = [:]
    private var cluts: [UInt8: CLUT] = [:]
    private var page: [(region: UInt8, x: Int, y: Int)] = []
    private var timeout = 0
    private var sawPage = false
    private var canvas = (width: 720, height: 576)
    private var window = (x: 0, y: 0)

    /// No region on air is larger than the largest canvas; anything beyond is
    /// a damaged packet asking for a lot of memory.
    private static let maximumSide = 4096

    init(track: Int, compositionPage: UInt16, ancillaryPage: UInt16) {
        self.track = track
        self.compositionPage = compositionPage
        self.ancillaryPage = ancillaryPage
    }

    func reset() {
        regions.removeAll()
        cluts.removeAll()
        page.removeAll()
        sawPage = false
    }

    /// `b` is the payload of one PES packet, which holds one display set.
    func decode(_ b: [UInt8], pts: UInt64) -> SubtitleCue? {
        guard b.count > 2, b[0] == 0x20, b[1] == 0x00 else { return nil }
        sawPage = false
        var i = 2
        while i + 6 <= b.count, b[i] == 0x0F {
            let type = b[i + 1]
            let pageID = Self.u16(b, i + 2)
            let length = Int(Self.u16(b, i + 4))
            let start = i + 6, end = start + length
            guard end <= b.count else { break }
            if pageID == compositionPage || pageID == ancillaryPage {
                let segment = Array(b[start..<end])
                switch type {
                case 0x10 where pageID == compositionPage: parsePage(segment)
                case 0x11: parseRegion(segment)
                case 0x12: parseCLUT(segment)
                case 0x13: parseObject(segment)
                case 0x14: parseDisplay(segment)
                default: break
                }
            }
            i = end
        }
        guard sawPage else { return nil }
        return SubtitleCue(track: track, pts: pts, end: pts + UInt64(max(timeout, 1)) * 90_000,
                           content: compose())
    }

    // MARK: - Segments

    private func parsePage(_ b: [UInt8]) {
        guard b.count >= 2 else { return }
        timeout = Int(b[0])
        // Acquisition point or mode change: everything is sent afresh.
        let state = (b[1] >> 2) & 0x03
        if state == 1 || state == 2 {
            regions.removeAll()
            cluts.removeAll()
        }
        page.removeAll()
        var i = 2
        while i + 6 <= b.count {
            page.append((b[i], Int(Self.u16(b, i + 2)), Int(Self.u16(b, i + 4))))
            i += 6
        }
        sawPage = true
    }

    private func parseRegion(_ b: [UInt8]) {
        guard b.count >= 10 else { return }
        let id = b[0]
        var fill = b[1] & 0x08 != 0
        let width = Int(Self.u16(b, 2)), height = Int(Self.u16(b, 4))
        guard (1...Self.maximumSide).contains(width), (1...Self.maximumSide).contains(height) else { return }
        let depth: Int
        switch (b[6] >> 2) & 0x07 {
        case 1: depth = 2
        case 2: depth = 4
        case 3: depth = 8
        default: return
        }
        let background = depth == 8 ? b[8] : depth == 4 ? b[9] >> 4 : (b[9] >> 2) & 0x03

        var region: Region
        if let known = regions[id], known.width == width, known.height == height, known.depth == depth {
            region = known
        } else {
            region = Region(width: width, height: height, depth: depth, clut: b[7], pixels: [])
            fill = true
        }
        region.clut = b[7]
        if fill { region.pixels = [UInt8](repeating: background, count: width * height) }

        region.objects.removeAll()
        var i = 10
        while i + 6 <= b.count {
            let type = b[i + 2] >> 6
            region.objects.append(PlacedObject(id: Self.u16(b, i),
                                               x: Int(Self.u16(b, i + 2) & 0x0FFF),
                                               y: Int(Self.u16(b, i + 4) & 0x0FFF)))
            i += type == 1 || type == 2 ? 8 : 6
        }
        regions[id] = region
    }

    private func parseCLUT(_ b: [UInt8]) {
        guard b.count >= 2 else { return }
        var clut = cluts[b[0]] ?? CLUT()
        var i = 2
        while i + 2 <= b.count {
            let entry = Int(b[i]), flags = b[i + 1]
            i += 2
            var y: Int, cr: Int, cb: Int, t: Int
            if flags & 0x01 != 0 {
                guard i + 4 <= b.count else { break }
                (y, cr, cb, t) = (Int(b[i]), Int(b[i + 1]), Int(b[i + 2]), Int(b[i + 3]))
                i += 4
            } else {
                guard i + 2 <= b.count else { break }
                let v = Int(Self.u16(b, i))
                y = (v >> 10) << 2
                cr = ((v >> 6) & 0x0F) << 4
                cb = ((v >> 2) & 0x0F) << 4
                t = (v & 0x03) << 6
                i += 2
            }
            // Luminance zero means fully transparent, whatever else is set.
            if y == 0 { t = 255 }
            let color = Self.rgba(y: y, cr: cr, cb: cb, alpha: 255 - t)
            if flags & 0x80 != 0, entry < 4 { clut.two[entry] = color }
            if flags & 0x40 != 0, entry < 16 { clut.four[entry] = color }
            if flags & 0x20 != 0 { clut.eight[entry] = color }
        }
        cluts[b[0]] = clut
    }

    private func parseDisplay(_ b: [UInt8]) {
        guard b.count >= 5 else { return }
        canvas = (Int(Self.u16(b, 1)) + 1, Int(Self.u16(b, 3)) + 1)
        window = b[0] & 0x08 != 0 && b.count >= 13
            ? (Int(Self.u16(b, 5)), Int(Self.u16(b, 9)))
            : (0, 0)
    }

    private func parseObject(_ b: [UInt8]) {
        guard b.count >= 7, (b[2] >> 2) & 0x03 == 0 else { return }
        let id = Self.u16(b, 0)
        let keepsColorOne = b[2] & 0x02 != 0
        let topLength = Int(Self.u16(b, 3)), bottomLength = Int(Self.u16(b, 5))
        guard 7 + topLength + bottomLength <= b.count else { return }
        let top = Array(b[7..<(7 + topLength)])
        // With no second field the first one is used for both.
        let bottom = bottomLength > 0
            ? Array(b[(7 + topLength)..<(7 + topLength + bottomLength)])
            : top
        for key in Array(regions.keys) {
            for object in regions[key]?.objects ?? [] where object.id == id {
                draw(top, into: key, x: object.x, y: object.y, keepsColorOne: keepsColorOne)
                draw(bottom, into: key, x: object.x, y: object.y + 1, keepsColorOne: keepsColorOne)
            }
        }
    }

    // MARK: - Pixels

    /// Draws one field of an object: every second line, from `y` on.
    private func draw(_ data: [UInt8], into key: UInt8, x originX: Int, y originY: Int, keepsColorOne: Bool) {
        // Taken out of the dictionary while drawing, or each pixel run would
        // copy the whole picture.
        guard var region = regions.removeValue(forKey: key) else { return }
        defer { regions[key] = region }
        var map2to4: [UInt8] = [0x0, 0x7, 0x8, 0xF]
        var map2to8: [UInt8] = [0x00, 0x77, 0x88, 0xFF]
        var map4to8: [UInt8] = (0..<16).map { UInt8($0 * 0x11) }
        var x = originX, y = originY
        var bits = BitReader(data)

        func put(_ code: UInt8, _ run: Int, from depth: Int) {
            defer { x += run }
            if keepsColorOne, code == 1 { return }
            // More colours than the region has: a damaged packet, and an index
            // its palette can't answer.
            guard depth <= region.depth else { return }
            guard y < region.height, x < region.width, run > 0 else { return }
            var value = code
            if depth == 2, region.depth == 4 { value = map2to4[Int(code & 3)] }
            if depth == 2, region.depth == 8 { value = map2to8[Int(code & 3)] }
            if depth == 4, region.depth == 8 { value = map4to8[Int(code & 15)] }
            let start = y * region.width
            for column in x..<min(x + run, region.width) { region.pixels[start + column] = value }
        }

        while bits.remaining >= 8 {
            switch bits.read(8) {
            case 0x10: Self.read2Bit(&bits) { put($0, $1, from: 2) }
            case 0x11: Self.read4Bit(&bits) { put($0, $1, from: 4) }
            case 0x12: Self.read8Bit(&bits) { put($0, $1, from: 8) }
            case 0x20: map2to4 = (0..<4).map { _ in UInt8(bits.read(4)) }
            case 0x21: map2to8 = (0..<4).map { _ in UInt8(bits.read(8)) }
            case 0x22: map4to8 = (0..<16).map { _ in UInt8(bits.read(8)) }
            case 0xF0: x = originX; y += 2
            default: return
            }
        }
    }

    private static func read2Bit(_ bits: inout BitReader, _ put: (UInt8, Int) -> Void) {
        defer { bits.align() }
        while bits.remaining > 0 {
            let code = bits.read(2)
            if code != 0 { put(UInt8(code), 1); continue }
            if bits.read(1) == 1 {
                let run = bits.read(3) + 3
                put(UInt8(bits.read(2)), run)
            } else if bits.read(1) == 1 {
                put(0, 1)
            } else {
                switch bits.read(2) {
                case 0: return
                case 1: put(0, 2)
                case 2: let run = bits.read(4) + 12; put(UInt8(bits.read(2)), run)
                default: let run = bits.read(8) + 29; put(UInt8(bits.read(2)), run)
                }
            }
        }
    }

    private static func read4Bit(_ bits: inout BitReader, _ put: (UInt8, Int) -> Void) {
        defer { bits.align() }
        while bits.remaining > 0 {
            let code = bits.read(4)
            if code != 0 { put(UInt8(code), 1); continue }
            if bits.read(1) == 0 {
                let run = bits.read(3)
                if run == 0 { return }
                put(0, run + 2)
            } else if bits.read(1) == 0 {
                let run = bits.read(2) + 4
                put(UInt8(bits.read(4)), run)
            } else {
                switch bits.read(2) {
                case 0: put(0, 1)
                case 1: put(0, 2)
                case 2: let run = bits.read(4) + 9; put(UInt8(bits.read(4)), run)
                default: let run = bits.read(8) + 25; put(UInt8(bits.read(4)), run)
                }
            }
        }
    }

    private static func read8Bit(_ bits: inout BitReader, _ put: (UInt8, Int) -> Void) {
        defer { bits.align() }
        while bits.remaining > 0 {
            let code = bits.read(8)
            if code != 0 { put(UInt8(code), 1); continue }
            let colored = bits.read(1) == 1
            let run = bits.read(7)
            if colored {
                put(UInt8(bits.read(8)), run)
            } else {
                if run == 0 { return }
                put(0, run)
            }
        }
    }

    /// Reads past the end yield zeros, which every string above takes as its
    /// end.
    private struct BitReader {
        private let bytes: [UInt8]
        private var position = 0
        init(_ bytes: [UInt8]) { self.bytes = bytes }

        var remaining: Int { bytes.count * 8 - position }

        mutating func read(_ count: Int) -> Int {
            var value = 0
            for _ in 0..<count {
                value <<= 1
                if position < bytes.count * 8 {
                    value |= Int(bytes[position >> 3] >> UInt8(7 - position & 7)) & 1
                }
                position += 1
            }
            return value
        }

        mutating func align() { position = (position + 7) & ~7 }
    }

    // MARK: - Page

    private func compose() -> SubtitleCue.Content {
        let placed = page.compactMap { entry -> SubtitleBitmap.Region? in
            guard let region = regions[entry.region] else { return nil }
            let palette = (cluts[region.clut] ?? CLUT()).palette(depth: region.depth)
            return Self.cropped(region, palette: palette, x: entry.x + window.x, y: entry.y + window.y)
        }
        guard !placed.isEmpty else { return .clear }
        return .bitmap(SubtitleBitmap(canvasWidth: canvas.width, canvasHeight: canvas.height,
                                      regions: placed))
    }

    /// The part of a region that has anything visible in it; nil if none has.
    private static func cropped(_ region: Region, palette: [UInt32], x: Int, y: Int) -> SubtitleBitmap.Region? {
        let visible = palette.map { $0 != 0 }
        var left = region.width, right = -1, top = region.height, bottom = -1
        for row in 0..<region.height {
            for column in 0..<region.width {
                let index = Int(region.pixels[row * region.width + column])
                guard index < visible.count, visible[index] else { continue }
                left = min(left, column); right = max(right, column)
                top = min(top, row); bottom = row
            }
        }
        guard right >= left else { return nil }
        let width = right - left + 1
        var pixels: [UInt8] = []
        pixels.reserveCapacity(width * (bottom - top + 1))
        for row in top...bottom {
            let start = row * region.width + left
            pixels += region.pixels[start..<(start + width)]
        }
        return SubtitleBitmap.Region(x: x + left, y: y + top, width: width, height: bottom - top + 1,
                                     pixels: pixels, palette: palette)
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) << 8 | UInt16(b[i + 1]) }

    // MARK: - Colours

    /// BT.601, studio range, as the standard prescribes.
    private static func rgba(y: Int, cr: Int, cb: Int, alpha: Int) -> UInt32 {
        let luma = 1.164 * Double(y - 16), red = Double(cr - 128), blue = Double(cb - 128)
        return pack(Int((luma + 1.596 * red).rounded()),
                    Int((luma - 0.813 * red - 0.391 * blue).rounded()),
                    Int((luma + 2.018 * blue).rounded()),
                    alpha)
    }

    /// Premultiplied, laid out as R, G, B, A in memory.
    private static func pack(_ r: Int, _ g: Int, _ b: Int, _ a: Int) -> UInt32 {
        func part(_ v: Int) -> UInt32 { UInt32((min(max(v, 0), 255) * a + 127) / 255) }
        return (part(r) | part(g) << 8 | part(b) << 16 | UInt32(a) << 24).littleEndian
    }
}

private extension DVBSubtitleDecoder {
    static func on(_ i: Int, _ bit: Int, _ value: Int) -> Int { i & bit != 0 ? value : 0 }
}

/// The palettes a stream gets when it sends none of its own (clause 10).
fileprivate extension DVBSubtitleDecoder.CLUT {
    static let defaultTwo = DVBSubtitleDecoder.defaultPalette(depth: 2)
    static let defaultFour = DVBSubtitleDecoder.defaultPalette(depth: 4)
    static let defaultEight = DVBSubtitleDecoder.defaultPalette(depth: 8)
}

private extension DVBSubtitleDecoder {
    static func defaultPalette(depth: Int) -> [UInt32] {
        switch depth {
        case 2:
            return [0, pack(255, 255, 255, 255), pack(0, 0, 0, 255), pack(127, 127, 127, 255)]
        case 4:
            return (0..<16).map { i in
                if i == 0 { return 0 }
                let level = i < 8 ? 255 : 127
                return pack(on(i, 1, level), on(i, 2, level), on(i, 4, level), 255)
            }
        default:
            return (0..<256).map { i in
                if i == 0 { return 0 }
                if i < 8 { return pack(on(i, 1, 255), on(i, 2, 255), on(i, 4, 255), 63) }
                switch i & 0x88 {
                case 0x00, 0x08:
                    return pack(on(i, 1, 85) + on(i, 0x10, 170), on(i, 2, 85) + on(i, 0x20, 170),
                                on(i, 4, 85) + on(i, 0x40, 170), i & 0x08 != 0 ? 127 : 255)
                case 0x80:
                    return pack(127 + on(i, 1, 43) + on(i, 0x10, 85), 127 + on(i, 2, 43) + on(i, 0x20, 85),
                                127 + on(i, 4, 43) + on(i, 0x40, 85), 255)
                default:
                    return pack(on(i, 1, 43) + on(i, 0x10, 85), on(i, 2, 43) + on(i, 0x20, 85),
                                on(i, 4, 43) + on(i, 0x40, 85), 255)
                }
            }
        }
    }
}

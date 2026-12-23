import Foundation

/// Picks the subtitle pages out of a teletext stream (ETSI EN 300 472, page
/// format EN 300 706) and turns them into cues.
///
/// Only presentation level 1 is read, plus the accented characters of packet
/// 26 — subtitles don't use more. Alphabets other than Latin are not
/// supported.
final class TeletextSubtitleDecoder {
    /// Magazine and page as on the remote: 0x150 for page 150.
    typealias Page = Int

    /// A page flagged as subtitles was found carrying text. Called for every
    /// such page; the receiver knows which ones were announced already.
    var onPage: ((Page) -> Void)?
    var onCue: ((Page, _ pts: UInt64, _ end: UInt64, SubtitleCue.Content) -> Void)?

    /// Teletext has no display duration. A page stays up until it is replaced,
    /// and is repeated while it does; this is for when the replacement is lost.
    static let maximumDuration: UInt64 = 20 * 90_000

    private struct OpenPage {
        let page: Page
        let pts: UInt64
        let charset: Int
        /// 24 rows of 40 characters, nil where nothing was received.
        var rows: [Int: [UInt8]] = [:]
        /// Characters from packet 26, by row and column.
        var accents: [Int: [Int: Character]] = [:]
    }
    /// By magazine: eight pages can be in transmission at once.
    private var open: [Int: OpenPage] = [:]
    private var lastContent: [Page: SubtitleCue.Content] = [:]
    /// Announced in the programme map, so they count without the page's own
    /// subtitle flag, which some broadcasters leave out.
    private let announced: Set<Page>

    init(announced: Set<Page>) { self.announced = announced }

    func reset() {
        open.removeAll()
        lastContent.removeAll()
    }

    /// `b` is the payload of one PES packet.
    func decode(_ b: [UInt8], pts: UInt64) {
        guard let identifier = b.first, (0x10...0x1F).contains(identifier) else { return }
        var i = 1
        while i + 2 <= b.count {
            let unit = b[i], length = Int(b[i + 1])
            let start = i + 2
            guard start + length <= b.count else { return }
            if unit == 0x02 || unit == 0x03, length >= 44, b[start + 1] == 0xE4 {
                packet(b[(start + 2)..<(start + 44)].map { Self.reversed[Int($0)] }, pts: pts)
            }
            i = start + length
        }
    }

    /// End of stream: hand over pages still waiting for their end.
    func flush() {
        for magazine in open.keys.sorted() { close(magazine) }
    }

    // MARK: - Packets

    /// 42 bytes, least significant bit first on air.
    private func packet(_ p: [UInt8], pts: UInt64) {
        guard let low = Self.hamming84(p[0]), let high = Self.hamming84(p[1]) else { return }
        let address = low | high << 4
        let magazine = address & 7 == 0 ? 8 : address & 7
        let row = address >> 3
        switch row {
        case 0: header(p, magazine: magazine, pts: pts)
        case 1...24:
            guard open[magazine] != nil else { return }
            open[magazine]?.rows[row] = p[2...].map { byte in
                // Odd parity; a damaged character becomes a space.
                byte.nonzeroBitCount & 1 == 1 ? byte & 0x7F : 0x20
            }
        case 26: accents(p, magazine: magazine)
        default: break
        }
    }

    private func header(_ p: [UInt8], magazine: Int, pts: UInt64) {
        let n = p[2..<10].map { Self.hamming84($0) }
        guard let units = n[0], let tens = n[1], let flags2 = n[5], let flags4 = n[7] else { return }
        // A header ends the page before it. In serial mode that is so across
        // magazines, not just within its own.
        if flags4 & 1 == 1 { flush() } else { close(magazine) }

        guard units <= 9, tens <= 9 else { return }     // also the time filler, FF
        let page = magazine << 8 | tens << 4 | units
        let isSubtitle = flags2 & 0x08 != 0
        guard isSubtitle || announced.contains(page) else { return }
        open[magazine] = OpenPage(page: page, pts: pts, charset: flags4 >> 1)
    }

    /// Packet 26: single characters placed over the basic page.
    private func accents(_ p: [UInt8], magazine: Int) {
        guard open[magazine] != nil else { return }
        var row = 0
        for i in stride(from: 3, to: 42, by: 3) {
            let triplet = Self.hamming2418(p[i], p[i + 1], p[i + 2])
            let address = triplet & 0x3F, mode = (triplet >> 6) & 0x1F, data = triplet >> 11
            if address >= 40 {
                if mode == 0x1F { return }              // terminator
                if mode == 0x04 { row = address == 40 ? 24 : address - 40 }
                continue
            }
            guard row > 0, data >= 0x20 else { continue }
            if mode == 0x0F, let character = Self.supplementary[data - 0x20] {
                open[magazine]?.accents[row, default: [:]][address] = character
            } else if mode > 0x10, let mark = Self.marks[mode - 0x11] {
                let composed = String(UnicodeScalar(UInt8(data))) + String(mark)
                open[magazine]?.accents[row, default: [:]][address] =
                    composed.precomposedStringWithCanonicalMapping.first
            }
        }
    }

    // MARK: - Pages

    private func close(_ magazine: Int) {
        guard let page = open.removeValue(forKey: magazine) else { return }
        let lines = page.rows.keys.sorted().compactMap { row in
            Self.line(row, page.rows[row] ?? [], accents: page.accents[row] ?? [:], charset: page.charset)
        }
        let content: SubtitleCue.Content = lines.isEmpty ? .clear : .text(lines)
        // An empty page over an empty page: sent all the time in the pauses.
        if content == .clear, lastContent[page.page] == .clear { return }
        lastContent[page.page] = content
        if content != .clear { onPage?(page.page) }
        onCue?(page.page, page.pts, page.pts + Self.maximumDuration, content)
    }

    /// The boxed part of a row. A subtitle page shows the picture everywhere
    /// outside its boxes, so whatever else is in the row is not meant to be
    /// seen.
    private static func line(_ row: Int, _ bytes: [UInt8], accents: [Int: Character], charset: Int) -> SubtitleLine? {
        var runs: [SubtitleLine.Run] = []
        var color: UInt8 = 7
        var boxed = false, mosaic = false
        for (column, byte) in bytes.enumerated() {
            var character: Character = " "
            switch byte {
            case 0x00...0x07: color = byte; mosaic = false
            case 0x10...0x17: mosaic = true
            case 0x0B: boxed = true
            case 0x0A: boxed = false
            case 0x20...: if !mosaic { character = accents[column] ?? letter(byte, charset) }
            default: break
            }
            guard boxed else { continue }
            if let last = runs.last, last.color == color || character == " " {
                runs[runs.count - 1].text.append(character)
            } else {
                runs.append(.init(text: String(character), color: color))
            }
        }
        // Trim the padding around the text, and squeeze the gaps that control
        // characters leave between two colours.
        for i in runs.indices {
            runs[i].text = runs[i].text.replacingOccurrences(of: " {2,}", with: " ", options: .regularExpression)
        }
        while let first = runs.first {
            runs[0].text = String(first.text.drop { $0 == " " })
            if runs[0].text.isEmpty { runs.removeFirst() } else { break }
        }
        while var last = runs.last {
            while last.text.last == " " { last.text.removeLast() }
            if last.text.isEmpty { runs.removeLast() } else { runs[runs.count - 1] = last; break }
        }
        return runs.isEmpty ? nil : SubtitleLine(row: row, runs: runs)
    }

    // MARK: - Characters

    /// Thirteen positions of the Latin alphabet differ by country.
    private static let nationalPositions: [UInt8] = [
        0x23, 0x24, 0x40, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x7B, 0x7C, 0x7D, 0x7E,
    ]
    /// By the header's C12–C14, C12 being the lowest bit.
    private static let national: [[Character]] = [
        Array("£$@←½→↑#—¼‖¾÷"),     // English
        Array("éïàëêùî#èâôûç"),     // French
        Array("#¤ÉÄÖÅÜ_éäöåü"),     // Swedish, Finnish, Hungarian
        Array("#ůčťžýířéáěúš"),     // Czech, Slovak
        Array("#$§ÄÖÜ^_°äöüß"),     // German
        Array("ç$¡áéíóú¿üñèà"),     // Portuguese, Spanish
        Array("£$é°ç→↑#ùàòèì"),     // Italian
    ]

    private static func letter(_ byte: UInt8, _ charset: Int) -> Character {
        if byte == 0x7F { return " " }
        if let index = nationalPositions.firstIndex(of: byte) {
            return national[charset < national.count ? charset : 0][index]
        }
        return Character(UnicodeScalar(byte))
    }

    /// Combining marks for packet 26, modes 0x11–0x1F.
    private static let marks: [UnicodeScalar?] = [
        "\u{300}", "\u{301}", "\u{302}", "\u{303}", "\u{304}", "\u{306}", "\u{307}", "\u{308}",
        "\u{323}", "\u{30A}", "\u{327}", "\u{332}", "\u{30B}", "\u{328}", "\u{30C}",
    ]

    /// The Latin supplementary set (G2) from 0x20 on. A dot marks a position
    /// without a character.
    private static let supplementary: [Character?] = {
        let rows = [
            " ¡¢£$¥#§¤‘“«←↑→↓", "°±²³×µ¶·÷’”»¼½¾¿", "................",
            "―¹®©™♪₠‰α.......", "ΩÆĐªĦ.ĲĿŁØŒºÞŦŊŉ", "ĸæđðħıĳŀłøœßþŧŋ.",
        ]
        return rows.joined().map { $0 == "." ? nil : $0 }
    }()

    // MARK: - Error protection

    private static let reversed: [UInt8] = (0..<256).map { value in
        (0..<8).reduce(UInt8(0)) { $0 | (UInt8(value >> $1 & 1) << (7 - $1)) }
    }

    /// Nibble by received byte; nil when more than one bit is wrong.
    private static let hammingTable: [Int?] = {
        let codes: [UInt8] = [0x15, 0x02, 0x49, 0x5E, 0x64, 0x73, 0x38, 0x2F,
                              0xD0, 0xC7, 0x8C, 0x9B, 0xA1, 0xB6, 0xFD, 0xEA]
        return (0..<256).map { byte in
            codes.firstIndex { ($0 ^ UInt8(byte)).nonzeroBitCount <= 1 }
        }
    }()
    private static func hamming84(_ byte: UInt8) -> Int? { hammingTable[Int(byte)] }

    /// The 18 data bits of a Hamming 24/18 triplet, taken as received. A wrong
    /// accent is not worth correcting for.
    private static func hamming2418(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Int {
        Int(a >> 2 & 0x01) | Int(a >> 4 & 0x07) << 1 | Int(b & 0x7F) << 4 | Int(c & 0x7F) << 11
    }
}

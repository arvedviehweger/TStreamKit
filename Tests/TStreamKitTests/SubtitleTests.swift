import XCTest
@testable import TStreamKit

// MARK: - Builders

/// Builds the two subtitle formats the way a broadcaster would.
private enum Sub {
    static let videoPID: UInt16 = 0x100, dvbPID: UInt16 = 0x200, textPID: UInt16 = 0x201

    /// A PES packet with its length filled in, which is what ends a subtitle.
    static func pes(pts: UInt64?, payload: [UInt8]) -> [UInt8] {
        let header: [UInt8] = pts.map { [0x80, 0x80, 0x05] + TS.timestamp($0, prefix: 2) } ?? [0x80, 0x00, 0x00]
        let length = header.count + payload.count
        return [0, 0, 1, 0xBD, UInt8(length >> 8), UInt8(length & 0xFF)] + header + payload
    }

    /// Splits a PES or section over as many packets as it needs.
    static func packets(pid: UInt16, _ bytes: [UInt8], counter: inout UInt8) -> [UInt8] {
        var out: [UInt8] = []
        for start in stride(from: 0, to: bytes.count, by: 184) {
            out += TS.packet(pid: pid, payloadUnitStart: start == 0, continuityCounter: counter,
                             payload: Array(bytes[start..<min(start + 184, bytes.count)]))
            counter = (counter + 1) & 0x0F
        }
        return out
    }

    // DVB

    static func segment(_ type: UInt8, page: UInt16, _ body: [UInt8]) -> [UInt8] {
        [0x0F, type, UInt8(page >> 8), UInt8(page & 0xFF), UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
    }

    /// A 16×2 region at (100, 500) whose first line is 4 pixels of colour 1 and
    /// whose second is 8 pixels of colour 2.
    static func displaySet(page: UInt16, shows: Bool = true) -> [UInt8] {
        var b: [UInt8] = [0x20, 0x00]
        b += segment(0x10, page: page, [5, 0x08] + (shows ? [1, 0, 0, 100, 0x01, 0xF4] : []))
        if shows {
            b += segment(0x11, page: page, [1, 0, 0, 16, 0, 2, 0x08, 0, 0, 0, 0, 7, 0, 0, 0, 0])
            // Entry 1 red-ish via YCrCb full range, entry 2 white.
            b += segment(0x12, page: page, [0, 0, 1, 0x41, 81, 240, 90, 0, 2, 0x41, 235, 128, 128, 0])
            let top: [UInt8] = [0x11, 0x11, 0x11, 0x00, 0xF0]           // 1,1,1,1, end
            // run of 8, colour 2: 0000 1 1 10 wouldn't fit; 0000 1 0 .. covers 4–7,
            // so 4 + 4 pixels: 0000 1000 0010, twice, then the end.
            let bottom: [UInt8] = [0x11, 0x08, 0x20, 0x82, 0x00, 0xF0]
            b += segment(0x13, page: page, [0, 7, 0, 0, UInt8(top.count), 0, UInt8(bottom.count)] + top + bottom)
        }
        return b + segment(0x80, page: page, []) + [0xFF]
    }

    // Teletext

    static let hamming: [UInt8] = [0x15, 0x02, 0x49, 0x5E, 0x64, 0x73, 0x38, 0x2F,
                                   0xD0, 0xC7, 0x8C, 0x9B, 0xA1, 0xB6, 0xFD, 0xEA]

    static func unit(magazine: Int, row: Int, _ body: [UInt8]) -> [UInt8] {
        let address = (magazine & 7) | row << 3
        let packet = [hamming[address & 15], hamming[address >> 4]] + body
        precondition(packet.count == 42)
        return [0x03, 44, 0xF4, 0xE4] + packet.map { byte in
            (0..<8).reduce(UInt8(0)) { $0 | (byte >> $1 & 1) << (7 - $1) }
        }
    }

    static func header(page: Int, subtitle: Bool = true, charset: Int = 4, serial: Bool = true) -> [UInt8] {
        let nibbles = [page & 15, page >> 4 & 15, 0, 8, 0, subtitle ? 8 : 0, 0, charset << 1 | (serial ? 1 : 0)]
        return unit(magazine: page >> 8, row: 0, nibbles.map { hamming[$0] } + [UInt8](repeating: 0x20, count: 32))
    }

    /// `text` in teletext codes, padded to a full row and given odd parity.
    static func row(_ row: Int, magazine: Int = 1, _ text: [UInt8]) -> [UInt8] {
        let padded = text + [UInt8](repeating: 0x20, count: 40 - text.count)
        return unit(magazine: magazine, row: row, padded.map { $0.nonzeroBitCount & 1 == 1 ? $0 : $0 | 0x80 })
    }

    static let filler = header(page: 0x1FF, subtitle: false)

    // Programme map

    static let dvbDescriptor: [UInt8] =
        [0x59, 16] + Array("deu".utf8) + [0x10, 0, 1, 0, 1] + Array("eng".utf8) + [0x24, 0, 2, 0, 2]
    static let textDescriptor: [UInt8] =
        [0x56, 10] + Array("deu".utf8) + [0x01 << 3 | 1, 0x00] + Array("deu".utf8) + [0x05 << 3 | 1, 0x50]
}

private final class SubtitleSpy: StreamDemuxerOutput {
    var tracks: [TStreamSubtitleTrack] = []
    var cues: [SubtitleCue] = []
    var audioTracks: [TStreamAudioTrack] = []

    func demuxerDidParseVideoFormat(_ codec: VideoCodec, extradata: Data?, pixelAspect: PixelAspect?) {}
    func demuxerDidProduceVideo(_ data: Data, codec: VideoCodec, pts: UInt64, dts: UInt64, isKeyframe: Bool) {}
    func demuxerDidDetectAudioOnly() {}
    func demuxerDidParseAudioFormat(_ format: AudioFormat) {}
    func demuxerDidProduceAudio(_ unit: AccessUnit) {}
    func demuxerDidFail(_ error: TStreamError) {}
    func demuxerDidUpdateAudioTracks(_ tracks: [TStreamAudioTrack], selected: Int?) { audioTracks = tracks }
    func demuxerDidUpdateSubtitleTracks(_ tracks: [TStreamSubtitleTrack]) { self.tracks = tracks }
    func demuxerDidProduceSubtitle(_ cue: SubtitleCue) { cues.append(cue) }
}

// MARK: - Demuxing

final class SubtitleDemuxingTests: XCTestCase {
    private let spy = SubtitleSpy()
    private let demuxer = TSStreamDemuxer()
    private var counters: [UInt16: UInt8] = [:]

    override func setUp() {
        super.setUp()
        demuxer.output = spy
    }

    private func send(_ pid: UInt16, _ bytes: [UInt8]) {
        demuxer.consume(Data(Sub.packets(pid: pid, bytes, counter: &counters[pid, default: 0])))
    }

    private func sendMap(extraAudio: Int = 0) {
        send(0, TS.pat(pmtPID: 0x1000))
        var streams: [(streamType: UInt8, pid: UInt16, descriptors: [UInt8])] = (0..<(1 + extraAudio)).map {
            (0x03, 0x110 + UInt16($0), [0x0A, 4] + Array("deu".utf8) + [0])
        }
        streams.append((0x06, Sub.dvbPID, Sub.dvbDescriptor))
        streams.append((0x06, Sub.textPID, Sub.textDescriptor))
        send(0x1000, TS.pmt(videoPID: Sub.videoPID, audio: streams))
    }

    func testListsBothFormatsWithEveryLanguage() {
        sendMap()
        XCTAssertEqual(spy.tracks.map(\.language), ["deu", "eng", "deu"])
        XCTAssertEqual(spy.tracks.map(\.format), [.dvb, .dvb, .teletext(page: "150")])
        XCTAssertEqual(spy.tracks.map(\.isForHardOfHearing), [false, true, true])
        XCTAssertEqual(Set(spy.tracks.map(\.id)).count, 3)
    }

    /// The map used to be read from its first packet only, which dropped
    /// whatever came last. That is where the subtitles are.
    func testReadsAProgrammeMapSpanningPackets() {
        sendMap(extraAudio: 20)
        XCTAssertEqual(spy.audioTracks.count, 21)
        XCTAssertEqual(spy.tracks.count, 3)
    }

    /// With a packet missing the map is not guessed at; the next repeat has it.
    func testWaitsForTheNextMapAfterALostPacket() {
        send(0, TS.pat(pmtPID: 0x1000))
        let map = TS.pmt(videoPID: Sub.videoPID, audio: (0..<40).map { (0x03, 0x110 + $0, [0x0A, 4, 0x64, 0x65, 0x75, 0]) })
        var counter: UInt8 = 0
        var bytes = Sub.packets(pid: 0x1000, map, counter: &counter)
        XCTAssertGreaterThan(bytes.count, 2 * 188)
        bytes.removeSubrange(188..<376)
        demuxer.consume(Data(bytes))
        XCTAssertTrue(spy.audioTracks.isEmpty)
        demuxer.consume(Data(Sub.packets(pid: 0x1000, map, counter: &counter)))
        XCTAssertEqual(spy.audioTracks.count, 40)
    }

    /// A subtitle has to come out when it is complete, not when the next one
    /// begins, which may be a minute later.
    func testSubtitleIsFinishedByItsOwnLength() throws {
        sendMap()
        send(Sub.dvbPID, Sub.pes(pts: 900_000, payload: Sub.displaySet(page: 1)))
        let cue = try XCTUnwrap(spy.cues.first)
        XCTAssertEqual(spy.cues.count, 1)
        XCTAssertEqual(cue.track, spy.tracks[0].id)
        XCTAssertEqual(cue.pts, 900_000)
        XCTAssertEqual(cue.end, 900_000 + 5 * 90_000)
    }

    /// Two languages share the PID; each page belongs to its own track.
    func testPagesOnOnePIDAreKeptApart() {
        sendMap()
        send(Sub.dvbPID, Sub.pes(pts: 900_000, payload: Sub.displaySet(page: 2)))
        XCTAssertEqual(spy.cues.map(\.track), [spy.tracks[1].id])
    }

    func testTeletextWithoutTimestampTakesThePicturesOne() {
        sendMap()
        for pts in [UInt64(900_000), 903_600] {
            send(Sub.videoPID, TS.pes(streamID: 0xE0, pts: pts, payload: [0, 0, 1, 9]))
        }
        send(Sub.textPID, Sub.pes(pts: nil, payload: [0x10] + Sub.header(page: 0x150)
                                  + Sub.row(22, [0x0B, 0x0B] + Array("Hallo".utf8)) + Sub.filler))
        XCTAssertEqual(spy.cues.map(\.pts), [900_000])
        XCTAssertEqual(spy.cues.map(\.track), [spy.tracks[2].id])
    }

    /// Private channels often announce only page 100. A page that says it is
    /// a subtitle and has text on it becomes a track of its own, and stays one
    /// after a seek.
    func testFindsUnannouncedTeletextPage() {
        sendMap()
        let page = [0x10] + Sub.header(page: 0x149) + Sub.row(22, [0x0B, 0x0B] + Array("Ja".utf8)) + Sub.filler
        send(Sub.textPID, Sub.pes(pts: 900_000, payload: page))
        XCTAssertEqual(spy.tracks.count, 4)
        XCTAssertEqual(spy.tracks.last?.format, .teletext(page: "149"))
        XCTAssertNil(spy.tracks.last?.language)

        let id = spy.tracks.last?.id
        demuxer.reset()
        sendMap()
        XCTAssertEqual(spy.tracks.count, 4)
        XCTAssertEqual(spy.tracks.last?.id, id)
    }
}

// MARK: - DVB

final class DVBSubtitleDecoderTests: XCTestCase {
    private func decode(_ bytes: [UInt8]) -> SubtitleCue? {
        DVBSubtitleDecoder(track: 1, compositionPage: 1, ancillaryPage: 1).decode(bytes, pts: 0)
    }

    func testDrawsAndCropsARegion() throws {
        guard case .bitmap(let bitmap)? = decode(Sub.displaySet(page: 1))?.content else {
            return XCTFail("no picture")
        }
        XCTAssertEqual(bitmap.canvasWidth, 720)
        XCTAssertEqual(bitmap.canvasHeight, 576)
        let region = try XCTUnwrap(bitmap.regions.first)
        XCTAssertEqual([region.x, region.y, region.width, region.height], [100, 500, 8, 2])
        XCTAssertEqual(region.pixels, [1, 1, 1, 1, 0, 0, 0, 0] + [UInt8](repeating: 2, count: 8))
        let red = withUnsafeBytes(of: region.palette[1]) { Array($0) }
        XCTAssertGreaterThan(red[0], 240)
        XCTAssertLessThan(red[1], 15)
        XCTAssertEqual(red[3], 255)
        XCTAssertNotNil(region.makeImage())
    }

    func testEmptyPageClears() {
        XCTAssertEqual(decode(Sub.displaySet(page: 1, shows: false))?.content, .clear)
    }

    /// An HD service places its subtitles on a canvas of its own.
    func testHonoursTheDisplayDefinition() {
        var set = Sub.displaySet(page: 1)
        set.insert(contentsOf: Sub.segment(0x14, page: 1, [0, 0x07, 0x7F, 0x04, 0x37]), at: 2)
        guard case .bitmap(let bitmap)? = decode(set)?.content else { return XCTFail("no picture") }
        XCTAssertEqual([bitmap.canvasWidth, bitmap.canvasHeight], [1920, 1080])
    }

    /// Pixels with more colours than the region was set up for. Their values
    /// are not in its palette.
    func testIgnoresPixelsDeeperThanTheRegion() {
        for (depth, type, pixels) in [(UInt8(2), UInt8(0x12), [UInt8(200), 201, 0, 0]),
                                      (1, 0x12, [200, 0, 0]), (1, 0x11, [0xFF, 0x00])] {
            var set: [UInt8] = [0x20, 0x00]
            set += Sub.segment(0x10, page: 1, [5, 0x08, 1, 0, 0, 0, 0, 0])
            set += Sub.segment(0x11, page: 1, [1, 0x08, 0, 16, 0, 2, depth << 2, 0, 0, 0x14, 0, 7, 0, 0, 0, 0])
            let string = [type] + pixels + [0xF0]
            set += Sub.segment(0x13, page: 1, [0, 7, 0, 0, UInt8(string.count), 0, 0] + string)
            guard case .bitmap(let bitmap)? = decode(set)?.content else { return XCTFail("no picture") }
            // Only the background is left.
            XCTAssertEqual(Set(bitmap.regions[0].pixels ?? []), [1])
        }
    }

    /// Reception errors reach the decoder; whatever they do to a packet, it
    /// must not crash.
    func testSurvivesDamagedPackets() {
        var generator = SystemRandomNumberGenerator()
        let original = Sub.displaySet(page: 1)
        for _ in 0..<5_000 {
            var damaged = original
            for _ in 0..<Int.random(in: 1...6, using: &generator) {
                damaged[Int.random(in: 2..<damaged.count, using: &generator)] = .random(in: 0...255, using: &generator)
            }
            _ = decode(Array(damaged.prefix(Int.random(in: 0...damaged.count, using: &generator))))
        }
    }
}

// MARK: - Teletext

final class TeletextSubtitleDecoderTests: XCTestCase {
    private func decode(_ units: [[UInt8]], announced: Set<Int> = [0x150]) -> [SubtitleCue.Content] {
        let decoder = TeletextSubtitleDecoder(announced: announced)
        var contents: [SubtitleCue.Content] = []
        decoder.onCue = { _, _, _, content in contents.append(content) }
        decoder.decode([0x10] + units.flatMap { $0 }, pts: 90_000)
        decoder.flush()
        return contents
    }

    private func texts(_ content: SubtitleCue.Content?) -> [String] {
        guard case .text(let lines)? = content else { return [] }
        return lines.map(\.text)
    }

    /// German replaces brackets with umlauts.
    func testReadsUmlauts() {
        let codes = [0x0B, 0x0B] + Array("Gr}~e, [rger ]ber {l".utf8)
        XCTAssertEqual(texts(decode([Sub.header(page: 0x150), Sub.row(22, codes)]).first), ["Grüße, Ärger Üßer äl"
            .replacingOccurrences(of: "Üßer", with: "Über")])
    }

    func testKeepsColoursAndLines() {
        let contents = decode([
            Sub.header(page: 0x150),
            Sub.row(20, [0x20, 0x20, 0x03, 0x0B, 0x0B] + Array("Wo?".utf8) + [0x0A, 0x0A] + Array("weg".utf8)),
            Sub.row(22, [0x0B, 0x0B] + Array("Da".utf8) + [0x06] + Array("und dort".utf8)),
        ])
        guard case .text(let lines)? = contents.first else { return XCTFail("no text") }
        XCTAssertEqual(lines.map(\.row), [20, 22])
        XCTAssertEqual(lines[0].runs, [.init(text: "Wo?", color: 3)])
        XCTAssertEqual(lines[1].runs.map(\.color), [7, 6])
        XCTAssertEqual(lines[1].text, "Da und dort")
    }

    /// Text, then an empty page: that is how a subtitle is taken down. Repeats
    /// of the empty page say nothing new.
    func testEmptyPageClearsOnce() {
        let text = [Sub.header(page: 0x150), Sub.row(22, [0x0B, 0x0B] + Array("Text".utf8))]
        let empty = [Sub.header(page: 0x150)]
        let contents = decode(text + empty + empty + empty)
        XCTAssertEqual(contents.count, 2)
        XCTAssertEqual(contents.last, .clear)
    }

    func testIgnoresOrdinaryPages() {
        XCTAssertTrue(decode([Sub.header(page: 0x100, subtitle: false),
                              Sub.row(5, [0x0B, 0x0B] + Array("Nachrichten".utf8))]).isEmpty)
    }

    /// Unless pages are sent serially, one in another magazine doesn't end
    /// this one.
    func testParallelMagazinesDoNotInterrupt() {
        let contents = decode([
            Sub.header(page: 0x150, serial: false),
            Sub.header(page: 0x200, subtitle: false, serial: false),
            Sub.row(22, [0x0B, 0x0B] + Array("noch da".utf8)),
        ])
        XCTAssertEqual(texts(contents.first), ["noch da"])
    }

    func testSurvivesDamagedPackets() {
        var generator = SystemRandomNumberGenerator()
        let original = [0x10] + Sub.header(page: 0x150) + Sub.row(22, [0x0B, 0x0B] + Array("Text".utf8))
            + Sub.unit(magazine: 1, row: 26, [UInt8](repeating: 0x5A, count: 40)) + Sub.filler
        for _ in 0..<5_000 {
            var damaged = original
            for _ in 0..<12 {
                damaged[Int.random(in: 1..<damaged.count, using: &generator)] = .random(in: 0...255, using: &generator)
            }
            let decoder = TeletextSubtitleDecoder(announced: [0x150])
            decoder.decode(damaged, pts: 1)
            decoder.flush()
        }
    }
}

// MARK: - Timing

final class SubtitleTimelineTests: XCTestCase {
    private func cue(_ pts: UInt64, _ content: SubtitleCue.Content, end: UInt64? = nil, track: Int = 1) -> SubtitleCue {
        SubtitleCue(track: track, pts: pts, end: end ?? pts + 1_000, content: content)
    }
    private func text(_ string: String) -> SubtitleCue.Content {
        .text([SubtitleLine(row: 22, runs: [.init(text: string, color: 7)])])
    }

    func testFindsWhatIsOnScreen() {
        var timeline = SubtitleTimeline()
        timeline.insert(cue(100, text("eins")))
        timeline.insert(cue(300, .clear))
        timeline.insert(cue(400, text("zwei"), end: 500))
        XCTAssertNil(timeline.cue(track: 1, at: 99))
        XCTAssertEqual(timeline.cue(track: 1, at: 100)?.content, text("eins"))
        XCTAssertEqual(timeline.cue(track: 1, at: 299)?.content, text("eins"))
        XCTAssertNil(timeline.cue(track: 1, at: 300))
        XCTAssertEqual(timeline.cue(track: 1, at: 499)?.content, text("zwei"))
        XCTAssertNil(timeline.cue(track: 1, at: 500))
        XCTAssertNil(timeline.cue(track: 2, at: 150))
    }

    func testKeepsOrderAndForgetsOldCues() {
        var timeline = SubtitleTimeline()
        timeline.insert(cue(5_000, text("b")))
        timeline.insert(cue(1_000, text("a")))
        timeline.insert(cue(5_000, text("c")))
        XCTAssertEqual(timeline.count, 2)
        XCTAssertEqual(timeline.cue(track: 1, at: 1_500)?.content, text("a"))
        XCTAssertEqual(timeline.cue(track: 1, at: 5_500)?.content, text("c"))
        timeline.removeCues(endingBefore: 3_000)
        XCTAssertEqual(timeline.count, 1)
    }
}

/// The live buffer sits between the network and the player. Subtitles have to
/// get through it, also while the player is watching an older position.
final class SubtitleTimeshiftTests: XCTestCase {
    private final class Source: MediaSource {
        weak var delegate: MediaSourceDelegate?
        var onError: ((TStreamError) -> Void)?
        var isSeekable: Bool { false }
        func start() {}
        func stop() {}
        func pause() {}
        func resume() {}
        func seek(toFraction fraction: Double, completion: @escaping () -> Void) { completion() }
    }
    private final class Receiver: MediaSourceDelegate {
        let cue: XCTestExpectation, tracks: XCTestExpectation
        init(cue: XCTestExpectation, tracks: XCTestExpectation) { self.cue = cue; self.tracks = tracks }
        func mediaSource(_ source: MediaSource, didParseVideoFormat codec: VideoCodec, extradata: Data?, pixelAspect: PixelAspect?) {}
        func mediaSource(_ source: MediaSource, didProduceVideo data: Data, codec: VideoCodec, pts: UInt64, dts: UInt64, isKeyframe: Bool) {}
        func mediaSourceDidDetectAudioOnly(_ source: MediaSource) {}
        func mediaSource(_ source: MediaSource, didParseAudioFormat format: AudioFormat) {}
        func mediaSource(_ source: MediaSource, didProduceAudio unit: AccessUnit) {}
        func mediaSource(_ source: MediaSource, didFail error: TStreamError) {}
        func mediaSource(_ source: MediaSource, didUpdateAudioTracks tracks: [TStreamAudioTrack], selected: Int?) {}
        func mediaSource(_ source: MediaSource, didUpdateSubtitleTracks tracks: [TStreamSubtitleTrack]) { self.tracks.fulfill() }
        func mediaSource(_ source: MediaSource, didProduceSubtitle cue: SubtitleCue) { self.cue.fulfill() }
    }

    func testSubtitlesPassLiveAndWhilePaused() {
        let source = Source()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("subtitles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let timeshift = TimeshiftMediaSource(wrapping: source, configuration: .init(
            maximumDuration: 60, maximumBytes: 1_000_000, directory: directory))
        let cues = expectation(description: "cues"), tracks = expectation(description: "tracks")
        cues.expectedFulfillmentCount = 2
        let receiver = Receiver(cue: cues, tracks: tracks)
        timeshift.delegate = receiver

        let cue = SubtitleCue(track: 1, pts: 1, end: 2, content: .clear)
        source.delegate?.mediaSource(source, didUpdateSubtitleTracks: [])
        source.delegate?.mediaSource(source, didProduceSubtitle: cue)
        timeshift.beginHold()
        source.delegate?.mediaSource(source, didProduceSubtitle: cue)
        wait(for: [cues, tracks], timeout: 2)
        timeshift.stop()
    }
}

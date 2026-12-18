import XCTest
@testable import TStreamKit

/// The timeline is read straight from PES headers, so the bit layout and the
/// 33-bit wrap are what matter.
final class TSTimelineTests: XCTestCase {

    /// One TS packet opening a PES packet with `streamID` and `pts`.
    private func packet(streamID: UInt8, pts: UInt64, adaptation: Bool = false) -> [UInt8] {
        var p = [UInt8](repeating: 0xFF, count: 188)
        p[0] = 0x47
        p[1] = 0x40 | 0x01   // payload unit start, PID 0x100
        p[2] = 0x00
        var i = 4
        if adaptation {
            p[3] = 0x30      // adaptation field + payload
            p[4] = 7
            p[5] = 0x00
            i = 4 + 1 + 7
        } else {
            p[3] = 0x10      // payload only
        }
        let pes: [UInt8] = [
            0, 0, 1, streamID, 0, 0, 0x80, 0x80, 5,
            UInt8(0x21 | ((pts >> 29) & 0x0E)),
            UInt8((pts >> 22) & 0xFF),
            UInt8(((pts >> 14) & 0xFE) | 1),
            UInt8((pts >> 7) & 0xFF),
            UInt8(((pts << 1) & 0xFE) | 1),
        ]
        p.replaceSubrange(i..<(i + pes.count), with: pes)
        return p
    }

    func testReadsVideoTimestampsAndSkipsAudio() {
        let bytes = [0x12, 0x34] // junk before the first sync byte
            + packet(streamID: 0xE0, pts: 8_589_934_000)
            + packet(streamID: 0xC0, pts: 5)
            + packet(streamID: 0xE0, pts: 90_000, adaptation: true)
        let found = TSTimeline.videoPTS(in: Data(bytes))
        XCTAssertEqual(found, [8_589_934_000, 90_000])
    }

    func testFallsBackToAudioWithoutVideo() {
        let bytes = packet(streamID: 0xC0, pts: 1000) + packet(streamID: 0xC0, pts: 2000)
            + packet(streamID: 0xBD, pts: 3000)
        XCTAssertEqual(TSTimeline.videoPTS(in: Data(bytes)), [1000, 2000, 3000])
    }

    func testDurationCrossesTheWrap() {
        let start: UInt64 = (1 << 33) - 90_000      // one second before the wrap
        XCTAssertEqual(TSTimeline.seconds(from: start, to: 90_000), 2, accuracy: 0.0001)
        // A reordered frame just before the start counts as the start.
        XCTAssertEqual(TSTimeline.seconds(from: 900_000, to: 899_000), 0)
    }
}

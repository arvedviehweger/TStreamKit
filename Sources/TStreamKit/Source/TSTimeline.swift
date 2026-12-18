import Foundation

/// The real length of an MPEG-TS recording, and where in the file a moment of
/// it lies, read from the timestamps in the file itself.
///
/// The server's idea of a recording's length is the EPG slot. The file has
/// padding on both ends, or starts in the middle of the programme when the
/// recording was started late, so scrubbing by that length lands somewhere
/// else. The file's own timestamps are the only ones that match what the
/// player shows.
///
/// Reads go through `read`, so the HTTP and the local-file source share this.
/// Everything runs on the owning source's queue, and `read` must call back on
/// it too.
final class TSTimeline {
    typealias Reader = (_ offset: Int64, _ length: Int, _ completion: @escaping (Data?) -> Void) -> Void

    private let read: Reader
    /// First video timestamp of the file, 90 kHz. Positions count from here.
    private(set) var startPTS: UInt64?
    /// Seconds from `startPTS` to the last timestamp of the file.
    private(set) var duration: Double = 0
    /// File size the duration was measured at.
    private(set) var measuredBytes: Int64 = 0
    private var probing = false

    private static let headBytes = 512 * 1024
    /// Enough for several frames even at a high bitrate. The tail is read again
    /// every few seconds while a recording runs, and tvheadend serves a file
    /// still being written at only a few Mbit/s, so a bigger read takes away
    /// from playback.
    private static let tailBytes = 256 * 1024
    private static let seekProbeBytes = 256 * 1024
    private static let ptsMask: UInt64 = (1 << 33) - 1

    init(read: @escaping Reader) {
        self.read = read
    }

    var isKnown: Bool { startPTS != nil && duration > 0 && measuredBytes > 0 }

    /// Measures the file. Reads the start once and the end every time, so a
    /// growing file can be measured again. `completion` gets the start and the
    /// duration, or nil if the timestamps couldn't be read.
    func measure(length: Int64, completion: @escaping ((UInt64, Double)?) -> Void) {
        guard length > 0, !probing else { completion(nil); return }
        probing = true
        let finish: (UInt64?) -> Void = { [self] start in
            guard let start else { probing = false; completion(nil); return }
            let tailOffset = max(0, length - Int64(Self.tailBytes))
            read(tailOffset, Int(length - tailOffset)) { [self] data in
                probing = false
                guard let data, let last = Self.videoPTS(in: data).max(by: { Self.isBefore($0, $1) }) else {
                    completion(nil); return
                }
                let span = Self.seconds(from: start, to: last)
                guard span > 0 else { completion(nil); return }
                duration = span
                measuredBytes = length
                TStreamDiagnostics.log(
                    "timeline: start \(start), end \(last), \(String(format: "%.1f", span))s in \(length) bytes")
                completion((start, span))
            }
        }
        if let startPTS {
            finish(startPTS)
            return
        }
        read(0, Self.headBytes) { [self] data in
            // The earliest of the first few: B-frames put later timestamps
            // ahead of earlier ones in file order.
            let first = data.flatMap { Self.videoPTS(in: $0).prefix(8).min(by: { Self.isBefore($0, $1) }) }
            startPTS = first
            finish(first)
        }
    }

    /// Byte offset to start reading at so playback lands near `target` seconds.
    /// A first guess from the average rate, then corrected from the timestamps
    /// actually found there, because the bitrate is anything but constant.
    func offset(forSeconds target: Double, length: Int64, completion: @escaping (Int64) -> Void) {
        guard let startPTS, isKnown else { completion(0); return }
        let size = max(length, measuredBytes)
        var low: (bytes: Int64, time: Double) = (0, 0)
        var high: (bytes: Int64, time: Double) = (measuredBytes, duration)
        if target >= duration {
            // Past what was measured (a growing file): the end of the file is
            // the best guess there is.
            completion(max(0, size - Int64(Self.seekProbeBytes)))
            return
        }
        func step(_ remaining: Int) {
            let span = max(high.time - low.time, 0.001)
            let fraction = (target - low.time) / span
            var guess = low.bytes + Int64(Double(high.bytes - low.bytes) * fraction)
            guess = min(max(guess, low.bytes), max(low.bytes, high.bytes - Int64(Self.seekProbeBytes)))
            guess -= guess % 188
            read(guess, Self.seekProbeBytes) { data in
                guard let data, let pts = Self.videoPTS(in: data).first else {
                    completion(guess); return
                }
                let found = Self.seconds(from: startPTS, to: pts)
                TStreamDiagnostics.log(
                    "timeline: seek \(String(format: "%.1f", target))s, byte \(guess) is at \(String(format: "%.1f", found))s")
                if abs(found - target) < 1.5 || remaining == 0 {
                    // Land a little before the target: decoding starts at the
                    // next keyframe, which is usually up to a second later.
                    let bytesPerSecond = Double(self.measuredBytes) / self.duration
                    let back = max(0, found - target + 0.5)
                    let early = max(0, guess - Int64(bytesPerSecond * back))
                    completion(early - early % 188)
                    return
                }
                if found < target { low = (guess, found) } else { high = (guess, found) }
                step(remaining - 1)
            }
        }
        step(4)
    }

    // MARK: - Timestamps

    /// Seconds from `start` to `pts`, across a 33-bit wrap. A timestamp a little
    /// before `start` (reordered frames at the head) counts as zero.
    static func seconds(from start: UInt64, to pts: UInt64) -> Double {
        let delta = (pts &- start) & ptsMask
        if delta > ptsMask / 2 { return 0 }
        return Double(delta) / 90_000
    }

    /// Whether `a` comes before `b`, allowing for the wrap.
    private static func isBefore(_ a: UInt64, _ b: UInt64) -> Bool {
        let delta = (b &- a) & ptsMask
        return delta != 0 && delta <= ptsMask / 2
    }

    /// Presentation timestamps of the video PES headers in a run of TS
    /// packets, in file order. Falls back to audio for a stream with no video.
    /// The stream id in the PES header says what it is, so no PAT or PMT is
    /// needed — a chunk from the middle of the file has neither.
    static func videoPTS(in data: Data) -> [UInt64] {
        data.withUnsafeBytes { raw -> [UInt64] in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            let count = raw.count
            var start = 0
            while start + 188 * 2 < count {
                if base[start] == 0x47, base[start + 188] == 0x47, base[start + 376] == 0x47 { break }
                start += 1
            }
            var video: [UInt64] = []
            var audio: [UInt64] = []
            var offset = start
            while offset + 188 <= count {
                let p = base + offset
                offset += 188
                guard p[0] == 0x47, p[1] & 0x40 != 0 else { continue }
                let control = (p[3] >> 4) & 0x3
                guard control & 0x1 != 0 else { continue }
                var payload = 4
                if control & 0x2 != 0 { payload += 1 + Int(p[4]) }
                guard payload + 14 <= 188 else { continue }
                let pes = p + payload
                guard pes[0] == 0, pes[1] == 0, pes[2] == 1, pes[7] & 0x80 != 0 else { continue }
                let id = pes[3]
                let pts = (UInt64(pes[9] >> 1) & 0x7) << 30
                    | UInt64(pes[10]) << 22
                    | UInt64(pes[11] >> 1) << 15
                    | UInt64(pes[12]) << 7
                    | UInt64(pes[13] >> 1)
                if (0xE0...0xEF).contains(id) {
                    video.append(pts)
                } else if (0xC0...0xDF).contains(id) || id == 0xBD {
                    audio.append(pts)
                }
            }
            return video.isEmpty ? audio : video
        }
    }
}

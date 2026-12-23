import Foundation

/// The cues received so far, looked up by playback position.
///
/// Every track is collected, not just the selected one, so switching shows the
/// current subtitle at once and a rewind into the live buffer finds the old
/// ones without the buffer having to know about subtitles.
struct SubtitleTimeline {
    private var cues: [Int: [SubtitleCue]] = [:]

    /// Inserts by timestamp. A cue for a moment already covered replaces the
    /// old one.
    mutating func insert(_ cue: SubtitleCue) {
        var list = cues[cue.track] ?? []
        let index = Self.firstIndex(in: list, after: cue.pts)
        if index > 0, list[index - 1].pts == cue.pts {
            list[index - 1] = cue
        } else {
            list.insert(cue, at: index)
        }
        cues[cue.track] = list
    }

    /// The cue on screen at `time`; nil between subtitles.
    func cue(track: Int, at time: UInt64) -> SubtitleCue? {
        guard let list = cues[track] else { return nil }
        let index = Self.firstIndex(in: list, after: time)
        guard index > 0 else { return nil }
        let cue = list[index - 1]
        return time < cue.end && cue.content != .clear ? cue : nil
    }

    mutating func removeCues(endingBefore time: UInt64) {
        for (track, list) in cues {
            guard let first = list.first, first.end < time else { continue }
            cues[track] = list.filter { $0.end >= time }
        }
    }

    mutating func removeAll() { cues.removeAll() }

    var count: Int { cues.values.reduce(0) { $0 + $1.count } }

    private static func firstIndex(in list: [SubtitleCue], after time: UInt64) -> Int {
        var low = 0, high = list.count
        while low < high {
            let middle = (low + high) / 2
            if list[middle].pts <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

import Foundation

/// A container-agnostic stream source: fetches the bytes, demuxes them, and
/// hands the player raw video packets plus compressed audio.
///
/// The player only ever needs raw video (libavcodec does its own parsing) and
/// audio it can pass to the system decoder, so nothing here mentions a
/// container. `TSDemuxSource` reads MPEG-TS with the hand-written demuxer;
/// other containers (Matroska/WebM, fMP4) go through libavformat.
///
/// All delegate callbacks are delivered on the source's own private queue.
protocol MediaSource: AnyObject {
    var delegate: MediaSourceDelegate? { get set }
    var onError: ((TStreamError) -> Void)? { get set }

    func start()
    func stop()

    /// Backpressure: stop / resume reading from the network so a fast source
    /// (a recording, served as fast as the link allows) can't outrun the
    /// decoder and exhaust memory.
    func pause()
    func resume()

    /// Whether `seek(toFraction:)` can do anything. False for a live stream,
    /// which has no length to seek within.
    var isSeekable: Bool { get }

    /// Seek to a fraction (0…1) of the stream. Approximate — how the position is
    /// resolved is the source's business (byte offset for TS, index for
    /// libavformat). `completion` fires on the source's queue once the new read
    /// position is live, so the player can discard stale pre-seek data.
    func seek(toFraction fraction: Double, completion: @escaping () -> Void)

    /// Switch to another sound track, identified by `TStreamAudioTrack.id`.
    func selectAudioTrack(id: Int)

    /// Seek to a moment, in seconds from the first timestamp of the file. Only
    /// does anything once the source has reported a timeline through
    /// `mediaSource(_:didMeasureTimeline:duration:)`. `completion` fires on the
    /// source's queue like `seek(toFraction:)`'s.
    func seek(toSeconds seconds: Double, completion: @escaping () -> Void)
}

extension MediaSource {
    func selectAudioTrack(id: Int) {}
    func seek(toSeconds seconds: Double, completion: @escaping () -> Void) { completion() }
}

/// Output of a `MediaSource`. Timestamps are 90 kHz for every source — a
/// container with a different time base rescales before reporting.
protocol MediaSourceDelegate: AnyObject {
    /// The container described its video before any packet arrived. `extradata`
    /// is the codec setup record, which the decoder needs for length-prefixed
    /// H.264 in Matroska and MP4. MPEG-TS carries its parameter sets in the
    /// stream and never calls this.
    func mediaSource(_ source: MediaSource, didParseVideoFormat codec: VideoCodec, extradata: Data?,
                     pixelAspect: PixelAspect?)
    /// One chunk of the video stream. Annex-B bytes to be parsed when no format
    /// was announced, otherwise exactly one already-framed packet. `isKeyframe`
    /// marks a random-access point, which only the timeshift buffer reads.
    func mediaSource(_ source: MediaSource, didProduceVideo data: Data,
                     codec: VideoCodec, pts: UInt64, dts: UInt64, isKeyframe: Bool)
    /// The stream has no video: only audio will ever be produced. Sent once,
    /// before any packet, so the player can anchor its clock on the audio
    /// instead of waiting for a first frame.
    func mediaSourceDidDetectAudioOnly(_ source: MediaSource)
    func mediaSource(_ source: MediaSource, didParseAudioFormat format: AudioFormat)
    func mediaSource(_ source: MediaSource, didProduceAudio unit: AccessUnit)
    func mediaSource(_ source: MediaSource, didFail error: TStreamError)
    /// The sound tracks on offer, and which one is playing.
    func mediaSource(_ source: MediaSource, didUpdateAudioTracks tracks: [TStreamAudioTrack],
                     selected: Int?)
    /// The subtitle tracks on offer. Sent again when another one turns up.
    func mediaSource(_ source: MediaSource, didUpdateSubtitleTracks tracks: [TStreamSubtitleTrack])
    /// A subtitle, stamped with when to show it. Arrives as soon as it is
    /// received, for every track, also while an older position is replayed.
    func mediaSource(_ source: MediaSource, didProduceSubtitle cue: SubtitleCue)
    /// The recording's real extent, read from its own timestamps: the first
    /// one (90 kHz) and the seconds from there to the last. Sent again as a
    /// growing file gets longer.
    func mediaSource(_ source: MediaSource, didMeasureTimeline start: UInt64, duration: Double)
    /// Every byte of the recording has been read; nothing more will come.
    func mediaSourceDidFinish(_ source: MediaSource)
}

extension MediaSourceDelegate {
    func mediaSource(_ source: MediaSource, didUpdateSubtitleTracks tracks: [TStreamSubtitleTrack]) {}
    func mediaSource(_ source: MediaSource, didProduceSubtitle cue: SubtitleCue) {}
    func mediaSource(_ source: MediaSource, didMeasureTimeline start: UInt64, duration: Double) {}
    func mediaSourceDidFinish(_ source: MediaSource) {}
}

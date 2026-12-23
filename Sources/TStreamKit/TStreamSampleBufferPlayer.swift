import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Plays a raw HTTP MPEG-TS stream. Video is decoded by **libavcodec** (robust
/// error concealment + interlaced/non-IDR handling that VideoToolbox lacks for
/// German DVB broadcast) into `CVPixelBuffer`s rendered by an
/// `AVSampleBufferDisplayLayer`; audio (AAC / AC-3 / MP2→AAC) is decoded by the
/// system `AVSampleBufferAudioRenderer`. Both are driven by a shared
/// `AVSampleBufferRenderSynchronizer`.
final class TStreamSampleBufferPlayer: NSObject {
    /// The video output layer — host it in a view.
    let displayLayer = AVSampleBufferDisplayLayer()

    var onError: ((TStreamError) -> Void)?
    var onReadyToPlay: (() -> Void)?
    /// The stream carries no video — a radio channel. Called on the main thread
    /// as soon as the source says so, which is before playback starts, so a host
    /// can put something on screen instead of leaving the display layer black.
    var onAudioOnly: (() -> Void)?
    /// The sound tracks the stream offers and which one is playing, on the main
    /// thread. Sent once the programme map is parsed, and again after a switch.
    var onAudioTracks: (([TStreamAudioTrack], Int?) -> Void)?
    /// The subtitle tracks the stream offers, on the main thread. None is shown
    /// until `selectSubtitleTrack(id:)`.
    var onSubtitleTracks: (([TStreamSubtitleTrack]) -> Void)?
    /// What to draw over the picture right now, on the main thread; nil takes
    /// it off again.
    var onSubtitle: ((SubtitleFrame?) -> Void)?
    /// Shape of the picture in square pixels, on the main thread. Subtitles are
    /// placed relative to it, not to the view around it.
    var onVideoSize: ((CGSize) -> Void)?
    /// Reports elapsed playback seconds (relative to the first frame) ~4×/sec
    /// once the clock is running. Delivered on the main thread.
    var onProgress: ((TimeInterval) -> Void)?
    /// The recording's real length in seconds, read from its own timestamps.
    /// Sent on the main thread once it is known, and again as a recording that
    /// is still being written grows. Positions from `onProgress` and for
    /// `seek(toSeconds:)` count from the same start.
    var onDuration: ((TimeInterval) -> Void)?
    /// State of the live buffer, reported twice a second on the main thread
    /// while timeshift is enabled. Runs off its own timer rather than the
    /// playback clock, so the delay keeps growing visibly while paused.
    var onTimeshiftStatus: ((TStreamTimeshiftStatus) -> Void)?

    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let source: MediaSource
    /// The same object as `source` when the live buffer is enabled, kept
    /// separately for the rewind controls. Nil for recordings and for live
    /// playback without timeshift.
    private let timeshift: TimeshiftMediaSource?
    private var statusTimer: DispatchSourceTimer?
    /// Serializes video decode + display drain + all playback state.
    private let renderQueue = DispatchQueue(label: "com.tstream.render")
    /// Serializes the audio drain so refilling the audio renderer is never
    /// blocked behind a slow libavcodec video decode on `renderQueue` — under
    /// sustained HD load (and thermal throttling) that starved the renderer and
    /// produced the intermittent audio dropouts. All audio-only state below
    /// (`audioQueue`, `audioRequesting`, `audioFormatDesc`, `audioStopped`,
    /// `audioGateOpen`) is confined to this queue.
    private let audioRenderQueue = DispatchQueue(label: "com.tstream.audio")

    private let videoTimescale: CMTimeScale = 90_000

    // Video: libavcodec → CVPixelBuffer → display layer.
    private var ffDecoder: TStreamFFVideoDecoder?
    private var videoQueue: [CMSampleBuffer] = []
    private var sawVideo = false
    /// Set once a container has described its video out of band, which also
    /// means its packets arrive pre-framed. False for MPEG-TS, whose bytes are
    /// a raw Annex-B stream. Both survive a seek, since the stream doesn't change.
    private var videoIsPacketized = false
    /// Codec setup record from that container. Can legitimately be nil even when
    /// packetized: VP8 in WebM carries no setup record.
    private var videoExtradata: Data?
    /// Pixel shape the container advertised, for codecs that cannot signal one.
    /// Nil for MPEG-TS, which always has it in the bitstream.
    private var videoPixelAspect: PixelAspect?

    // Audio: compressed AAC/AC-3 → system audio renderer. Confined to
    // `audioRenderQueue`.
    private var audioFormatDesc: CMAudioFormatDescription?
    private var audioQueue: [CMSampleBuffer] = []
    /// Audio-side mirror of `stopped`, set on `audioRenderQueue`.
    private var audioStopped = false
    /// Whether the audio arriving is already-decoded PCM rather than compressed
    /// packets. Confined to `audioRenderQueue` with the rest of the audio state.
    private var isPCMAudio = false
    /// Gates audio ingest: audio only flows once video has been seen, and is
    /// closed again on seek until the first post-seek keyframe reopens it. This
    /// is the audio-queue-local stand-in for `sawVideo` + `discardingUntilSeek`,
    /// which live on `renderQueue`. Toggled via `openAudioGate` / `closeAudioGate`.
    private var audioGateOpen = false
    /// Audio-queue mirror of `audioOnly`: with no video to time the stream
    /// against, every audio packet also has to drive the playback clock and the
    /// backpressure check, which live on `renderQueue`.
    private var audioDrivesClock = false

    private var clockStarted = false
    /// Set once the source has measured the file. On `renderQueue`.
    private var hasTimeline = false
    /// Stop the clock when the data runs out instead of playing on into
    /// nothing. Only for a file that is still being written: reading at the
    /// writer's pace can drain the buffer, and a clock that keeps going leaves
    /// every frame that arrives afterwards late, so the picture lurches.
    private var rebuffersOnUnderrun = false
    /// Set while the clock is held because the buffer ran dry. On `renderQueue`.
    private var stalled = false
    /// The source has delivered its last byte, so running dry is the end of the
    /// recording rather than a reason to wait. On `renderQueue`.
    private var sourceFinished = false
    /// Whether `onPlaybackEnded` has fired for the current position.
    private var reportedEnd = false
    /// Playback reached the end of the recording. Main thread, once (again
    /// after a seek back).
    var onPlaybackEnded: (() -> Void)?
    /// Waiting for data (true) and playing again (false), on the main thread.
    /// Only a recording reports this; a live stream never stalls the clock.
    var onBufferingChange: ((Bool) -> Void)?
    private var underrunTimer: DispatchSourceTimer?
    /// Received footage needed ahead of the clock before a stall ends.
    private let rebufferSeconds = 3.0
    /// User-initiated pause (distinct from the backpressure source pause). While
    /// set, the synchronizer rate is held at 0 so video *and* audio freeze.
    private var userPaused = false
    private var progressObserver: Any?
    /// PTS of the very first sample of the whole stream — the anchor for absolute
    /// position reporting. Unlike `firstPTS` it is NOT reset on a seek, so
    /// `onProgress` keeps reporting the true offset within the recording.
    private var streamStartPTS: CMTime?
    /// True between requesting a seek and the source confirming the new request
    /// has started. While set, decoded frames are discarded so stale pre-seek
    /// data can't anchor the clock at the wrong position.
    private var discardingUntilSeek = false
    /// PTS anchor for the current segment (reset on every seek). Video sets the
    /// pace wherever there is any; on an audio-only stream the audio does.
    private var firstPTS: CMTime?
    private var latestPTS: CMTime = .zero
    private let prerollSeconds = 1.0
    /// How much *received* video a container stream must have before the clock
    /// starts. tvheadend's transcoding profiles (Matroska, WebM, MP4) send their
    /// output in bursts: measured on a VP8 WebM channel, the bytes stop for up
    /// to 2.3 s between clusters while the content itself is a steady 25 fps.
    /// One second of lead ran dry in every such gap and the picture stuttered.
    /// MPEG-TS arrives evenly and keeps the short start. The extra lead waits
    /// compressed in `pendingVideo`, so it costs no decoded-frame memory.
    private let containerPrerollSeconds = 3.0
    /// First and newest PTS handed over by the source, before decoding. 90 kHz.
    private var firstReceivedPTS: UInt64?
    private var latestReceivedPTS: UInt64 = 0
    /// Set when the source reports the stream carries no video — a radio
    /// channel. Nothing will ever arrive to open the audio gate or anchor the
    /// clock, so the audio has to do both itself. On `renderQueue`; the
    /// audio-queue mirror is `audioDrivesClock`.
    private var audioOnly = false

    /// What the host asked for: video off because the app is in the background.
    /// Separate from `videoSuspended` because Picture in Picture overrides it —
    /// there the app is backgrounded but the picture is still on screen.
    private var videoSuspendRequested = false
    /// Whether video is actually off right now. On `renderQueue`.
    private var videoSuspended = false
    /// Set while the picture is showing in the Picture in Picture window, which
    /// is the one case where a backgrounded app must keep decoding.
    private var pictureInPictureActive = false

    /// `userPaused`, readable from the main thread. Picture in Picture asks for
    /// the play/pause state from its own delegate callbacks, and `userPaused`
    /// belongs to `renderQueue`.
    private let pausedLock = NSLock()
    private var pausedMirror = false
    var isPausedByUser: Bool {
        pausedLock.lock(); defer { pausedLock.unlock() }
        return pausedMirror
    }

    private func setPausedMirror(_ value: Bool) {
        pausedLock.lock(); pausedMirror = value; pausedLock.unlock()
        onPlaybackStateChange?()
    }

    /// Fired when the paused state changes, so Picture in Picture can refresh
    /// the button it draws. Called on `renderQueue`.
    var onPlaybackStateChange: (() -> Void)?

    // Subtitles. All on `renderQueue`.
    private var subtitles = SubtitleTimeline()
    private var selectedSubtitleTrack: Int?
    private var shownSubtitle: SubtitleCue?
    private var subtitleTimer: DispatchSourceTimer?
    /// How far back subtitles are kept: as far as the live buffer rewinds, or
    /// just enough for a recording, which is read again after a seek.
    private let subtitleHistory: UInt64
    private var videoSize = CGSize.zero

    // Whether each renderer currently has an active media-data request. We arm
    // it only while there is data to drain and stop when empty — otherwise the
    // renderer calls the (empty) block in a tight loop and pins a CPU core.
    private var videoRequesting = false
    private var audioRequesting = false
    private var stopped = false
    /// Whether a failure has already been passed on. Main queue only, like the
    /// `onError` callback it guards.
    private var reportedError = false

    // Backpressure: a recording arrives as fast as the link or the disk allows,
    // so it has to be held back in two places. What is buffered ahead is kept
    // *compressed* in `pendingVideo` and only decoded `decodeAheadSeconds` ahead
    // of the clock: a decoded 1080 frame is ~3 MB, and deinterlaced to 50 fps a
    // few seconds of them is most of an Apple TV's memory budget. Throttling
    // after decode was not enough — suspending the source stops new bytes, but
    // everything already handed over still got decoded, and on gigabit Ethernet
    // that overshoot got the app OOM-killed seconds into a recording. The source
    // itself is suspended once `maxPendingVideoBytes` are waiting (or, for a
    // stream without video, once the audio is `highWaterSeconds` ahead) and
    // resumed when a quarter of that has played. Short pauses matter: a
    // suspended request still runs its timeout, and at a low bitrate draining
    // half of the backlog took longer than that.
    private var sourcePaused = false
    private let highWaterSeconds = 4.0
    private let lowWaterSeconds = 2.0
    /// Must stay above `prerollSeconds`, or the clock would never start.
    private let decodeAheadSeconds = 1.5
    private let maxPendingVideoBytes = 24 * 1024 * 1024

    private struct PendingVideo {
        let data: Data
        let codec: VideoCodec
        let pts: UInt64
        let dts: UInt64
    }
    /// Compressed video waiting to be decoded, oldest first. On `renderQueue`.
    private var pendingVideo: [PendingVideo] = []
    private var pendingVideoHead = 0
    private var pendingVideoBytes = 0
    /// Whether a deferred `pumpDecode` is already queued.
    private var decodePumpScheduled = false

    convenience init(url: URL,
                     headers: [String: String] = [:],
                     credential: URLCredential? = nil,
                     timeshift: TStreamTimeshiftConfiguration? = nil,
                     followsGrowingFile: Bool = false,
                     isRecording: Bool = false) {
        // A downloaded recording is played straight off disk; `URLSession`
        // can't fetch `file:` URLs, and a local file needs no timeshift buffer
        // because it is already seekable end to end.
        guard !url.isFileURL else {
            self.init(source: FileMediaSource(url: url), timeshift: nil)
            enableRebuffering()
            return
        }
        let http = HTTPMediaSource(url: url, headers: headers, credential: credential,
                                   followsGrowth: followsGrowingFile,
                                   fetchesInChunks: isRecording || followsGrowingFile)
        if followsGrowingFile {
            self.init(source: http, timeshift: nil)
            enableRebuffering()
            return
        }
        if let timeshift {
            let wrapper = TimeshiftMediaSource(
                wrapping: http,
                configuration: TimeshiftBuffer.Configuration(
                    maximumDuration: timeshift.maximumDuration,
                    maximumBytes: timeshift.maximumBytes,
                    directory: timeshift.storageDirectory))
            self.init(source: wrapper, timeshift: wrapper,
                      subtitleHistory: timeshift.maximumDuration + 60)
        } else {
            self.init(source: http, timeshift: nil)
            // Only takes effect for a recording: `checkUnderrun` skips anything
            // without a length, which is what a live stream is.
            enableRebuffering()
        }
    }

    init(source: MediaSource, timeshift: TimeshiftMediaSource? = nil,
         subtitleHistory: TimeInterval = 60) {
        self.source = source
        self.subtitleHistory = UInt64(subtitleHistory * 90_000)
        self.timeshift = timeshift
        super.init()

        synchronizer.addRenderer(audioRenderer)
        synchronizer.addRenderer(displayLayer)

        source.delegate = self
        source.onError = { [weak self] error in self?.report(error) }
        // Losing the ring mid-replay leaves the player minutes behind the
        // packets now arriving, so flush and pick the live stream back up.
        timeshift?.onBufferingEnded = { [weak self] in
            self?.renderQueue.async {
                guard let self, !self.stopped else { return }
                self.flushForSeek()
                self.endSeekDiscard()
            }
        }
        if timeshift != nil { startStatusTimer() }
    }

    deinit {
        statusTimer?.cancel()
        underrunTimer?.cancel()
        subtitleTimer?.cancel()
        if let progressObserver { synchronizer.removeTimeObserver(progressObserver) }
        displayLayer.stopRequestingMediaData()
        audioRenderer.stopRequestingMediaData()
        source.stop()
    }

    func play() {
        configureAudioSession()
        source.start()
    }

    /// Freeze playback (video + audio) by holding the synchronizer at rate 0.
    /// The network source pauses itself via backpressure once the frozen clock
    /// stops draining the buffer, so we don't keep downloading indefinitely.
    func pause() {
        renderQueue.async {
            guard !self.userPaused, !self.stopped else { return }
            self.userPaused = true
            self.setPausedMirror(true)
            // If the clock hasn't started yet, `startClockIfReady` will honour
            // `userPaused` and bring it up at rate 0 (first frame shown, frozen).
            if self.clockStarted { self.synchronizer.rate = 0 }
            // With a live buffer, a pause is a timeshift: recording carries on
            // and resuming picks up exactly where the picture froze.
            self.timeshift?.beginHold()
        }
    }

    /// Resume after `pause()`: restart the clock, re-arm the drains (they stop
    /// themselves when the display layer fills while paused) and let the
    /// backpressure check resume the network source once the buffer drains.
    func resume() {
        renderQueue.async {
            guard self.userPaused, !self.stopped else { return }
            self.userPaused = false
            self.setPausedMirror(false)
            self.timeshift?.endHold()
            guard self.clockStarted else { return }
            // Still waiting for data: the underrun check restarts the clock.
            guard !self.stalled else { return }
            self.synchronizer.rate = 1
            self.armVideo()
            self.audioRenderQueue.async { self.armAudio() }
            self.scheduleResumeCheck()
        }
    }

    // MARK: - Audio tracks

    /// Switch to another sound track.
    ///
    /// Everything already queued is the previous codec, so the renderer is
    /// flushed and its format description dropped — the demuxer announces the
    /// new one as soon as it has parsed a frame of it. The clock keeps running
    /// off the video throughout, so the picture never stops; the sound returns
    /// within a frame or two.
    func selectAudioTrack(id: Int) {
        source.selectAudioTrack(id: id)
        audioRenderQueue.async { [weak self] in
            guard let self, !self.audioStopped else { return }
            self.audioRenderer.stopRequestingMediaData()
            self.audioRequesting = false
            self.audioRenderer.flush()
            self.audioQueue.removeAll()
            self.audioFormatDesc = nil
        }
    }

    // MARK: - Subtitles

    /// Show a subtitle track, or none.
    func selectSubtitleTrack(id: Int?) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped, self.selectedSubtitleTrack != id else { return }
            self.selectedSubtitleTrack = id
            self.subtitleTimer?.cancel()
            self.subtitleTimer = nil
            if id != nil {
                let timer = DispatchSource.makeTimerSource(queue: self.renderQueue)
                timer.schedule(deadline: .now(), repeating: 0.05, leeway: .milliseconds(10))
                timer.setEventHandler { [weak self] in self?.updateSubtitle() }
                self.subtitleTimer = timer
                timer.resume()
            }
            self.updateSubtitle()
        }
    }

    /// On `renderQueue`. Follows the playback clock, so a pause keeps the
    /// subtitle up and a rewind brings the old ones back.
    private func updateSubtitle() {
        var cue: SubtitleCue?
        if let track = selectedSubtitleTrack, clockStarted, !stopped {
            let time = CMTimeGetSeconds(synchronizer.currentTime())
            if time > 0 { cue = subtitles.cue(track: track, at: UInt64(time * 90_000)) }
        }
        guard cue != shownSubtitle else { return }
        // The same subtitle sent again is not a change worth redrawing.
        let isRepeat = cue?.content == shownSubtitle?.content
        shownSubtitle = cue
        guard !isRepeat else { return }
        let frame = cue.flatMap { SubtitleFrame($0.content) }
        DispatchQueue.main.async { [weak self] in self?.onSubtitle?(frame) }
    }

    // MARK: - Background audio

    /// Turn video off (or back on) while audio keeps playing — what an app needs
    /// when it goes to the background holding the `audio` background mode.
    ///
    /// The picture cannot be rendered with the screen off anyway, and the
    /// display layer stops asking for data there, which would stall the drain,
    /// back the source up and starve the audio. So video is dropped at ingest
    /// instead and the audio timeline takes over the clock — the same path a
    /// radio channel already uses.
    ///
    /// Ignored while Picture in Picture is up: that is a backgrounded app whose
    /// picture is still on screen.
    func setVideoSuspended(_ suspended: Bool) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped, self.videoSuspendRequested != suspended else { return }
            self.videoSuspendRequested = suspended
            self.applyVideoSuspension()
        }
    }

    /// On `renderQueue`.
    func setPictureInPictureActive(_ active: Bool) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped, self.pictureInPictureActive != active else { return }
            self.pictureInPictureActive = active
            self.applyVideoSuspension()
        }
    }

    /// On `renderQueue`.
    private func applyVideoSuspension() {
        let suspend = videoSuspendRequested && !pictureInPictureActive
        guard suspend != videoSuspended else { return }
        videoSuspended = suspend

        if suspend {
            displayLayer.stopRequestingMediaData()
            videoRequesting = false
            displayLayer.flush()
            // Decoded frames for a screen that is off are pure memory, and the
            // packets waiting behind them are worthless too: coming back needs
            // a keyframe regardless, and holding them would trip the pending
            // byte budget and suspend the source the audio is feeding from.
            videoQueue.removeAll()
            clearPendingVideo()
            ffDecoder = nil
            setAudioDrivesClock(true)
            TStreamDiagnostics.log("sbplayer: video suspended, audio carries the clock")
        } else {
            // A radio channel's audio never stops driving the clock.
            if !audioOnly { setAudioDrivesClock(false) }
            armVideo()
            // The source may have been parked by the audio-measured
            // backpressure; the video path needs it running again.
            scheduleResumeCheck()
            TStreamDiagnostics.log("sbplayer: video resumed")
        }
    }

    private func setAudioDrivesClock(_ value: Bool) {
        audioRenderQueue.async { [weak self] in
            guard let self, !self.audioStopped else { return }
            self.audioDrivesClock = value
        }
    }

    /// Seek to a fraction (0…1) of the recording. Approximate / GOP-accurate:
    /// how the position is resolved is the source's business, and decoding
    /// resumes at the next keyframe. Absolute position (`onProgress`) stays
    /// correct because it is anchored to `streamStartPTS`, not the per-segment
    /// `firstPTS`. A live stream isn't seekable and this does nothing.
    func seek(toFraction fraction: Double) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped, self.source.isSeekable else { return }
            self.flushForSeek()
            self.source.seek(toFraction: fraction) { [weak self] in
                self?.renderQueue.async { self?.endSeekDiscard() }
            }
        }
    }

    /// The recording being played has finished: stop waiting for more.
    func endGrowingFile() {
        (source as? HTTPMediaSource)?.endGrowth()
    }

    /// Seek to `seconds` from the start of the recording, found from the
    /// file's timestamps rather than by guessing at a byte fraction. Does
    /// nothing until `onDuration` has reported.
    func seek(toSeconds seconds: Double) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped, self.hasTimeline else { return }
            self.flushForSeek()
            self.source.seek(toSeconds: max(0, seconds)) { [weak self] in
                self?.renderQueue.async { self?.endSeekDiscard() }
            }
        }
    }

    // MARK: - Timeshift (live rewind)

    /// Whether the live buffer is usable right now.
    var isTimeshiftAvailable: Bool { timeshift?.isAvailable ?? false }

    /// Skip within the live buffer, relative to the current position. Negative
    /// values rewind. Playback restarts at the nearest keyframe at or before
    /// the target, the same accuracy a recording seek gives.
    func timeshiftSkip(by seconds: TimeInterval) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped, let timeshift = self.timeshift, timeshift.isAvailable else { return }
            let current = self.clockStarted
                ? self.synchronizer.currentTime()
                : (self.firstPTS ?? .zero)
            let target = CMTimeGetSeconds(current) + seconds
            guard target > 0 else { return }
            self.flushForSeek()
            timeshift.seek(toTimestamp: UInt64(target * 90_000)) { [weak self] in
                self?.renderQueue.async { self?.endSeekDiscard() }
            }
        }
    }

    /// Drop everything buffered ahead of the broadcast and rejoin it live.
    func timeshiftReturnToLive() {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped, let timeshift = self.timeshift, timeshift.isAvailable else { return }
            self.flushForSeek()
            timeshift.returnToLive { [weak self] in
                self?.renderQueue.async { self?.endSeekDiscard() }
            }
        }
    }

    /// On `renderQueue`. The recording has been read to its last byte and the
    /// clock has passed the last frame: tell the host once.
    private func checkForEnd() {
        guard sourceFinished, !reportedEnd, !stopped, clockStarted, !discardingUntilSeek,
              pendingVideoHead >= pendingVideo.count else { return }
        // In the background the picture isn't decoded, so the last frame says
        // nothing about where the sound has got to.
        guard audioOnly || !videoSuspended else { return }
        guard CMTimeCompare(synchronizer.currentTime(), latestPTS) >= 0 else { return }
        reportedEnd = true
        TStreamDiagnostics.log("sbplayer: reached the end")
        DispatchQueue.main.async { [weak self] in self?.onPlaybackEnded?() }
    }

    private func enableRebuffering() {
        rebuffersOnUnderrun = true
        startUnderrunTimer()
    }

    private func setStalled(_ value: Bool) {
        guard stalled != value else { return }
        stalled = value
        DispatchQueue.main.async { [weak self] in self?.onBufferingChange?(value) }
    }

    private func startUnderrunTimer() {
        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.checkUnderrun() }
        underrunTimer = timer
        timer.resume()
    }

    /// On `renderQueue`. Holds the clock once nothing received is left ahead of
    /// it, and lets it go again when there is `rebufferSeconds` of footage.
    private func checkUnderrun() {
        checkForEnd()
        guard rebuffersOnUnderrun, !stopped, clockStarted, !discardingUntilSeek,
              !audioOnly, firstReceivedPTS != nil, source.isSeekable else { return }
        // With the picture off in the background no video is taken in, so its
        // timestamps stop moving while the sound plays on fine.
        guard !videoSuspended else {
            if stalled { setStalled(false); if !userPaused { synchronizer.rate = 1 } }
            return
        }
        let clock = CMTimeGetSeconds(synchronizer.currentTime())
        let ahead = Double(latestReceivedPTS) / 90_000 - clock
        if !stalled {
            guard !userPaused, !sourceFinished, ahead < 0.2 else { return }
            setStalled(true)
            synchronizer.rate = 0
            TStreamDiagnostics.log("sbplayer: ran out of data, holding the clock")
        } else if ahead >= rebufferSeconds || sourceFinished {
            setStalled(false)
            TStreamDiagnostics.log("sbplayer: \(String(format: "%.1f", ahead))s buffered, playing on")
            guard !userPaused else { return }
            synchronizer.rate = 1
            armVideo()
            audioRenderQueue.async { self.armAudio() }
        }
    }

    /// Reports the buffer state on its own timer instead of the playback clock,
    /// which stops ticking exactly when the numbers matter most — while paused,
    /// as the delay behind live grows.
    private func startStatusTimer() {
        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.reportTimeshiftStatus() }
        statusTimer = timer
        timer.resume()
    }

    /// On `renderQueue`.
    private func reportTimeshiftStatus() {
        guard let onTimeshiftStatus else { return }
        guard !stopped, let timeshift, timeshift.isAvailable, let span = timeshift.bufferedSpan else {
            DispatchQueue.main.async { onTimeshiftStatus(.unavailable) }
            return
        }
        let current = clockStarted ? synchronizer.currentTime() : (firstPTS ?? .zero)
        let position = CMTimeGetSeconds(current)
        let earliest = Double(span.earliest) / 90_000
        let latest = Double(span.latest) / 90_000
        let live = timeshift.isPlayingLive
        let status = TStreamTimeshiftStatus(
            isAvailable: true,
            // Playing live means the couple of seconds of decode buffer are not
            // a delay the viewer should be told about.
            delaySeconds: live ? 0 : max(0, latest - position),
            rewindableSeconds: max(0, position - earliest),
            isAtLiveEdge: live)
        DispatchQueue.main.async { onTimeshiftStatus(status) }
    }

    /// Tear down all decode/render state for the current position so the seeked
    /// segment starts clean. Keeps `streamStartPTS` (absolute anchor) and the
    /// audio format. Runs on `renderQueue`.
    private func flushForSeek() {
        if let observer = progressObserver {
            synchronizer.removeTimeObserver(observer)
            progressObserver = nil
        }
        synchronizer.rate = 0
        displayLayer.stopRequestingMediaData(); videoRequesting = false
        displayLayer.flush()
        videoQueue.removeAll()
        clearPendingVideo()
        // Audio state lives on its own queue; flush it there and close the gate
        // so no stale pre-seek audio plays until the first post-seek keyframe.
        closeAudioGate(flush: true)
        ffDecoder = nil          // fresh decoder waits for the next keyframe
        clockStarted = false
        firstPTS = nil
        latestPTS = .zero
        firstReceivedPTS = nil
        latestReceivedPTS = 0
        sawVideo = false
        sourcePaused = false
        // A seek shows its own spinner until the new position plays.
        if stalled { setStalled(false) }
        sourceFinished = false
        reportedEnd = false
        discardingUntilSeek = true
        // A recording is read again from the new position; the live buffer is
        // not, so its subtitles have to stay.
        if timeshift == nil { subtitles.removeAll() }
        updateSubtitle()
    }

    func stop() {
        statusTimer?.cancel()
        statusTimer = nil
        underrunTimer?.cancel()
        underrunTimer = nil
        renderQueue.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.subtitleTimer?.cancel()
            self.subtitleTimer = nil
            self.subtitles.removeAll()
            if let observer = self.progressObserver {
                self.synchronizer.removeTimeObserver(observer)
                self.progressObserver = nil
            }
            self.displayLayer.stopRequestingMediaData()
            self.videoRequesting = false
            self.videoQueue.removeAll()
            self.clearPendingVideo()
            self.synchronizer.setRate(0, time: .invalid)
            self.displayLayer.flushAndRemoveImage()
            self.ffDecoder = nil
        }
        audioRenderQueue.async {
            self.audioStopped = true
            self.audioGateOpen = false
            self.audioRenderer.stopRequestingMediaData()
            self.audioRequesting = false
            self.audioQueue.removeAll()
            self.audioRenderer.flush()
            self.audioFormatDesc = nil
        }
        source.stop()
    }

    // MARK: - Drain (arm only while there's data; stop when empty)

    private func armVideo() {
        guard !stopped, !videoRequesting else { return }
        videoRequesting = true
        displayLayer.requestMediaDataWhenReady(on: renderQueue) { [weak self] in
            guard let self else { return }
            while self.displayLayer.isReadyForMoreMediaData {
                guard !self.stopped else {
                    self.displayLayer.stopRequestingMediaData()
                    self.videoRequesting = false
                    return
                }
                guard !self.videoQueue.isEmpty else {
                    self.displayLayer.stopRequestingMediaData()
                    self.videoRequesting = false
                    return
                }
                self.displayLayer.enqueue(self.videoQueue.removeFirst())
            }
        }
    }

    /// Runs on `audioRenderQueue` so a slow video decode on `renderQueue` can
    /// never delay refilling the audio renderer.
    private func armAudio() {
        guard !audioStopped, !audioRequesting else { return }
        audioRequesting = true
        audioRenderer.requestMediaDataWhenReady(on: audioRenderQueue) { [weak self] in
            guard let self else { return }
            while self.audioRenderer.isReadyForMoreMediaData {
                guard !self.audioStopped else {
                    self.audioRenderer.stopRequestingMediaData()
                    self.audioRequesting = false
                    return
                }
                guard !self.audioQueue.isEmpty else {
                    self.audioRenderer.stopRequestingMediaData()
                    self.audioRequesting = false
                    return
                }
                self.audioRenderer.enqueue(self.audioQueue.removeFirst())
            }
        }
    }

    /// Open/close the audio gate (on `audioRenderQueue`). Closing optionally
    /// flushes the renderer and drops any buffered audio — used on seek/stop.
    private func openAudioGate() {
        audioRenderQueue.async { self.audioGateOpen = true }
    }

    private func closeAudioGate(flush: Bool) {
        audioRenderQueue.async {
            self.audioGateOpen = false
            guard flush else { return }
            self.audioRenderer.stopRequestingMediaData()
            self.audioRequesting = false
            self.audioRenderer.flush()
            self.audioQueue.removeAll()
        }
    }

    // MARK: - Backpressure (on renderQueue)

    /// Seconds of video decoded ahead of the playback position. Before the clock
    /// starts we measure against the first PTS (we're still prerolling).
    private func bufferedAheadSeconds() -> Double {
        guard let firstPTS else { return 0 }
        let clock = clockStarted ? synchronizer.currentTime() : firstPTS
        return CMTimeGetSeconds(latestPTS - clock)
    }

    private func updateBackpressure() {
        guard !stopped, !sourcePaused else { return }
        guard pendingVideoBytes >= maxPendingVideoBytes
                || bufferedAheadSeconds() >= highWaterSeconds else { return }
        sourcePaused = true
        source.pause()
        TStreamDiagnostics.log(String(format: "sbplayer: holding the download, %.1fs decoded, %d bytes waiting",
                                      bufferedAheadSeconds(), pendingVideoBytes))
        scheduleResumeCheck()
    }

    /// Decodes waiting video until `decodeAheadSeconds` are ready ahead of the
    /// clock. Whatever is left is picked up by a deferred pump once the clock
    /// has moved on — also after the source has finished, when no new packet
    /// would trigger it.
    private func pumpDecode() {
        while pendingVideoHead < pendingVideo.count,
              !stopped, !discardingUntilSeek,
              bufferedAheadSeconds() < decodeAheadSeconds {
            let packet = pendingVideo[pendingVideoHead]
            pendingVideoHead += 1
            pendingVideoBytes -= packet.data.count
            decodeVideo(packet)
        }
        if pendingVideoHead == pendingVideo.count {
            pendingVideo.removeAll(keepingCapacity: true)
            pendingVideoHead = 0
        } else if pendingVideoHead > 512 {
            pendingVideo.removeFirst(pendingVideoHead)
            pendingVideoHead = 0
        }
        guard pendingVideoHead < pendingVideo.count, !stopped, !decodePumpScheduled else { return }
        decodePumpScheduled = true
        renderQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.decodePumpScheduled = false
            self.pumpDecode()
        }
    }

    private func clearPendingVideo() {
        pendingVideo.removeAll()
        pendingVideoHead = 0
        pendingVideoBytes = 0
    }

    /// While paused the drain blocks may stop firing (the display layer is full),
    /// so poll the clock until the buffer drains, then resume the download.
    private func scheduleResumeCheck() {
        renderQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.sourcePaused, !self.stopped else { return }
            if self.bufferedAheadSeconds() <= self.lowWaterSeconds,
               self.pendingVideoBytes <= self.maxPendingVideoBytes * 3 / 4 {
                self.sourcePaused = false
                self.source.resume()
            } else {
                self.scheduleResumeCheck()
            }
        }
    }

    /// Ingest stops discarding stale data here rather than at the call sites: an
    /// audio-only stream has no keyframe coming to reopen the audio gate, so
    /// this is also where it reopens. On `renderQueue`.
    private func endSeekDiscard() {
        discardingUntilSeek = false
        if audioOnly { openAudioGate() }
    }

    private func startClockIfReady() {
        guard !stopped, !clockStarted, let firstPTS else { return }
        guard CMTimeGetSeconds(latestPTS - firstPTS) >= prerollSeconds else { return }
        if videoIsPacketized, !audioOnly {
            guard let firstReceivedPTS,
                  Double(latestReceivedPTS &- firstReceivedPTS) / 90_000 >= containerPrerollSeconds
            else { return }
        }
        clockStarted = true
        // Honour a pause requested during buffering: bring the clock up frozen
        // (the first frame is presented) instead of auto-playing.
        synchronizer.setRate(userPaused ? 0 : 1.0, time: firstPTS)
        progressObserver = synchronizer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            // Report absolute offset within the recording (survives seeks).
            guard let self, let base = self.streamStartPTS else { return }
            self.onProgress?(max(0, CMTimeGetSeconds(time - base)))
        }
        DispatchQueue.main.async { [weak self] in self?.onReadyToPlay?() }
        TStreamDiagnostics.log("sbplayer: clock started at \(CMTimeGetSeconds(firstPTS))s")
    }

    /// An audio-only stream has no frames to anchor the clock on or to measure
    /// the buffer against, so its audio timeline stands in for the video one.
    /// On `renderQueue`, hopped to from the audio ingest.
    private func noteAudioTimeline(_ pts: CMTime) {
        guard !stopped, !discardingUntilSeek else { return }
        if streamStartPTS == nil { streamStartPTS = pts }
        if firstPTS == nil { firstPTS = pts }
        latestPTS = pts
        startClockIfReady()
        updateBackpressure()
    }

    /// Reports the first failure and nothing after it.
    ///
    /// A source announces a failure twice — once through its `onError` closure
    /// and once through the delegate — and both land here. A caller that reacts
    /// to a failure by rebuilding the player (retrying a stream on a different
    /// URL, say) must not be told again that the attempt it has already
    /// abandoned failed: the second report would arrive after the decision and
    /// undo it.
    private func report(_ error: TStreamError) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.reportedError else { return }
            self.reportedError = true
            self.onError?(error)
        }
    }

    private func configureAudioSession() {
        TStreamAudioSession.activateForPlayback()
    }
}

// MARK: - Demuxer consumption

extension TStreamSampleBufferPlayer: MediaSourceDelegate {
    func mediaSource(_ s: MediaSource, didParseVideoFormat codec: VideoCodec, extradata: Data?,
                     pixelAspect: PixelAspect?) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.videoIsPacketized = true
            self.videoExtradata = extradata
            self.videoPixelAspect = pixelAspect
            // A format can only arrive before the first packet, but rebuild
            // anyway so a mid-stream format change can't decode with stale setup.
            self.ffDecoder = nil
        }
    }

    func mediaSource(_ s: MediaSource, didProduceVideo data: Data, codec: VideoCodec,
                     pts: UInt64, dts: UInt64, isKeyframe: Bool) {
        // `isKeyframe` is for the timeshift buffer's benefit; libavcodec finds
        // its own restart point, so the decode path ignores it.
        renderQueue.async { [weak self] in self?.ingestRawVideo(data, codec: codec, pts: pts, dts: dts) }
    }

    func mediaSourceDidDetectAudioOnly(_ s: MediaSource) {
        DispatchQueue.main.async { [weak self] in self?.onAudioOnly?() }
        renderQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.audioOnly = true
            // Mid-seek the gate stays shut; `endSeekDiscard` opens it instead.
            guard !self.discardingUntilSeek else { return }
            self.openAudioGate()
        }
        audioRenderQueue.async { [weak self] in
            guard let self, !self.audioStopped else { return }
            self.audioDrivesClock = true
        }
    }

    func mediaSource(_ s: MediaSource, didParseAudioFormat format: AudioFormat) {
        let desc = CoreAudioSupport.formatDescription(for: format)
        let isPCM = format.codec == .pcm
        audioRenderQueue.async { [weak self] in
            guard let self, !self.audioStopped else { return }
            self.audioFormatDesc = desc
            self.isPCMAudio = isPCM
        }
    }

    func mediaSource(_ s: MediaSource, didProduceAudio unit: AccessUnit) {
        audioRenderQueue.async { [weak self] in self?.ingestAudio(unit) }
    }

    func mediaSource(_ s: MediaSource, didFail error: TStreamError) {
        report(error)
    }

    func mediaSource(_ s: MediaSource, didUpdateAudioTracks tracks: [TStreamAudioTrack],
                     selected: Int?) {
        DispatchQueue.main.async { [weak self] in self?.onAudioTracks?(tracks, selected) }
    }

    func mediaSource(_ s: MediaSource, didUpdateSubtitleTracks tracks: [TStreamSubtitleTrack]) {
        DispatchQueue.main.async { [weak self] in self?.onSubtitleTracks?(tracks) }
    }

    func mediaSource(_ s: MediaSource, didProduceSubtitle cue: SubtitleCue) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            // Still from before the seek. The live buffer keeps recording
            // through one, so there it counts.
            if self.discardingUntilSeek, self.timeshift == nil { return }
            self.subtitles.insert(cue)
            if self.clockStarted {
                let time = CMTimeGetSeconds(self.synchronizer.currentTime()) * 90_000
                if time > Double(self.subtitleHistory) {
                    self.subtitles.removeCues(endingBefore: UInt64(time) - self.subtitleHistory)
                }
            }
        }
    }

    func mediaSourceDidFinish(_ s: MediaSource) {
        renderQueue.async { [weak self] in self?.sourceFinished = true }
    }

    func mediaSource(_ s: MediaSource, didMeasureTimeline start: UInt64, duration: Double) {
        renderQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            // Positions count from the file's first timestamp, the same start
            // the source seeks from.
            self.streamStartPTS = CMTime(value: Int64(start), timescale: self.videoTimescale)
            self.hasTimeline = true
            DispatchQueue.main.async { [weak self] in self?.onDuration?(duration) }
        }
    }

    // MARK: ingest (video on renderQueue, audio on audioRenderQueue)

    private func ingestRawVideo(_ data: Data, codec: VideoCodec, pts: UInt64, dts: UInt64) {
        guard !stopped, !discardingUntilSeek, !videoSuspended else { return }
        pendingVideo.append(PendingVideo(data: data, codec: codec, pts: pts, dts: dts))
        pendingVideoBytes += data.count
        if firstReceivedPTS == nil { firstReceivedPTS = pts }
        latestReceivedPTS = max(latestReceivedPTS, pts)
        pumpDecode()
        // Decoding stops `decodeAheadSeconds` in, so once the longer container
        // preroll is in, nothing else would come back to start the clock.
        startClockIfReady()
        updateBackpressure()
    }

    private func decodeVideo(_ packet: PendingVideo) {
        let (data, codec, pts, dts) = (packet.data, packet.codec, packet.pts, packet.dts)
        if ffDecoder == nil {
            ffDecoder = TStreamFFVideoDecoder(codec: codec,
                                              packetized: videoIsPacketized,
                                              extradata: videoExtradata,
                                              pixelAspect: videoPixelAspect)
            if ffDecoder == nil {
                report(.unsupportedCodec("video decoder init failed"))
                return
            }
        }
        guard let ffDecoder else { return }
        if !sawVideo { sawVideo = true; openAudioGate() }
        for frame in ffDecoder.decode(data, pts: Int64(pts), dts: Int64(dts)) {
            enqueueVideoFrame(frame)
        }
    }

    private func enqueueVideoFrame(_ frame: TStreamFFVideoDecoder.DecodedFrame) {
        guard !stopped else { return }
        let pts = CMTime(value: frame.pts, timescale: videoTimescale)
        // Duration unknown per frame (25p vs 50p after deinterlace) — the
        // synchronizer drives display from PTS, so leave it invalid.
        guard let sample = Self.makeVideoSampleBuffer(
            pixelBuffer: frame.pixelBuffer, pts: pts, duration: .invalid) else { return }
        if streamStartPTS == nil { streamStartPTS = pts }
        if firstPTS == nil { firstPTS = pts }
        latestPTS = pts
        noteVideoSize(sample)
        videoQueue.append(sample)
        armVideo()
        startClockIfReady()
        updateBackpressure()
    }

    private func noteVideoSize(_ sample: CMSampleBuffer) {
        guard let description = CMSampleBufferGetFormatDescription(sample) else { return }
        let size = CMVideoFormatDescriptionGetPresentationDimensions(
            description, usePixelAspectRatio: true, useCleanAperture: false)
        guard size != videoSize else { return }
        videoSize = size
        DispatchQueue.main.async { [weak self] in self?.onVideoSize?(size) }
    }

    /// On `audioRenderQueue`. `audioGateOpen` stands in for `sawVideo` +
    /// `discardingUntilSeek`: it opens once video is seen and closes on seek.
    private func ingestAudio(_ unit: AccessUnit) {
        guard !audioStopped, audioGateOpen, let desc = audioFormatDesc else { return }
        let pts = CMTime(value: Int64(unit.pts), timescale: videoTimescale)
        // PCM arrives as many sample frames in one blob, so it has to be
        // described as such rather than as a single compressed packet.
        let sample = isPCMAudio
            ? Self.makePCMSampleBuffer(data: unit.data, formatDescription: desc, pts: pts)
            : Self.makeCompressedSampleBuffer(data: unit.data, formatDescription: desc, pts: pts)
        guard let sample else { return }
        audioQueue.append(sample)
        armAudio()
        if audioDrivesClock {
            renderQueue.async { [weak self] in self?.noteAudioTimeline(pts) }
        }
    }
}

// MARK: - CoreMedia construction

private extension TStreamSampleBufferPlayer {
    static func makeVideoSampleBuffer(pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc) == noErr, let formatDesc else { return nil }

        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc,
            sampleTiming: &timing, sampleBufferOut: &sampleBuffer) == noErr else { return nil }
        return sampleBuffer
    }

    /// Wraps interleaved PCM. Unlike a compressed packet this is many sample
    /// frames of equal size, so the buffer is described as `frames` samples of
    /// `bytesPerFrame` each and given a real duration.
    static func makePCMSampleBuffer(data: Data, formatDescription: CMFormatDescription, pts: CMTime) -> CMSampleBuffer? {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee,
              asbd.mBytesPerFrame > 0 else { return nil }
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        let frames = data.count / bytesPerFrame
        guard frames > 0 else { return nil }

        guard let blockBuffer = makeBlockBuffer(data.prefix(frames * bytesPerFrame)) else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sampleSize = bytesPerFrame
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer) == noErr else { return nil }
        return sampleBuffer
    }

    /// Copies `data` into a CMBlockBuffer that owns its memory.
    static func makeBlockBuffer(_ data: Data) -> CMBlockBuffer? {
        let bytes = [UInt8](data)
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        status = bytes.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: blockBuffer,
                                          offsetIntoDestination: 0, dataLength: bytes.count)
        }
        return status == kCMBlockBufferNoErr ? blockBuffer : nil
    }

    static func makeCompressedSampleBuffer(data: Data, formatDescription: CMFormatDescription, pts: CMTime) -> CMSampleBuffer? {
        let bytes = [UInt8](data)
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        status = bytes.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: blockBuffer,
                                          offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleSize = bytes.count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer) == noErr else { return nil }
        return sampleBuffer
    }
}

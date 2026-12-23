import Foundation

/// The stream source the player uses for anything served over HTTP: fetches
/// the bytes and hands them to the shared container pipeline.
///
/// All delegate callbacks are delivered on the private `queue`.
final class HTTPMediaSource: MediaSource {
    weak var delegate: MediaSourceDelegate?
    var onError: ((TStreamError) -> Void)?

    private let queue = DispatchQueue(label: "com.tstream.source")
    private let stream: HTTPByteStream
    private let pipeline = ContainerPipeline()
    private var failed = false
    private var stopped = false
    private lazy var timeline = TSTimeline { [weak self] offset, length, completion in
        guard let self else { return }
        self.stream.fetchRange(offset: offset, length: length, completion: completion)
    }
    private var timelineRequested = false
    /// Mirrors the stream's `followsGrowth`: while set, the timeline is
    /// measured again every few seconds. On `queue`.
    private var growing = false
    private static let remeasureInterval = 10.0

    init(url: URL, headers: [String: String] = [:], credential: URLCredential? = nil,
         configuration: URLSessionConfiguration = .default,
         followsGrowth: Bool = false,
         fetchesInChunks: Bool = false) {
        self.stream = HTTPByteStream(url: url, headers: headers, credential: credential,
                                     queue: queue, configuration: configuration,
                                     followsGrowth: followsGrowth,
                                     fetchesInChunks: fetchesInChunks)
        pipeline.output = self
        pipeline.onFail = { [weak self] error in self?.fail(error) }
        stream.onData = { [weak self] data in self?.ingest(data) }
        stream.onFinish = { [weak self] in
            guard let self else { return }
            self.pipeline.finish()
            self.delegate?.mediaSourceDidFinish(self)
        }
        stream.onReset = { [weak self] in self?.pipeline.reset() }
        stream.onError = { [weak self] error in self?.fail(error) }
        growing = followsGrowth
    }

    func start() { stream.start() }

    /// The file being read has stopped growing: play to its end and finish.
    func endGrowth() {
        stream.setFollowsGrowth(false)
        queue.async {
            self.growing = false
            // One last measurement for the final length.
            self.measureTimeline()
        }
    }

    /// On `queue`.
    private func measureTimeline() {
        guard !stopped, !failed else { return }
        // Learn how big the file is by now from a one-byte read: for one still
        // being written, the size from the first response is out of date.
        stream.fetchRange(offset: max(0, stream.length - 1), length: 1) { [weak self] _ in
            self?.measureTimelineNow()
        }
    }

    /// On `queue`.
    private func measureTimelineNow() {
        guard !stopped, !failed else { return }
        timeline.measure(length: stream.length) { [weak self] result in
            guard let self, !self.stopped, let (start, duration) = result else { return }
            self.delegate?.mediaSource(self, didMeasureTimeline: start, duration: duration)
        }
    }

    /// On `queue`.
    private func scheduleRemeasure() {
        queue.asyncAfter(deadline: .now() + Self.remeasureInterval) { [weak self] in
            guard let self, self.growing, !self.stopped, !self.failed else { return }
            self.measureTimeline()
            self.scheduleRemeasure()
        }
    }

    func seek(toSeconds seconds: Double, completion: @escaping () -> Void) {
        queue.async { [self] in
            guard !self.stopped, self.timeline.isKnown else { completion(); return }
            self.timeline.offset(forSeconds: seconds, length: self.stream.length) { [weak self] offset in
                guard let self, !self.stopped else { completion(); return }
                self.stream.seek(toByteOffset: offset, completion: completion)
            }
        }
    }
    func pause() { stream.pause() }
    func resume() { stream.resume() }

    func stop() {
        stream.stop()
        queue.async {
            self.stopped = true
            self.delegate = nil
            self.onError = nil
            self.pipeline.stop()
        }
    }

    /// Only a finite resource (a recording) has a length to seek within, and a
    /// container we never identified can't be seeked into either.
    var isSeekable: Bool { stream.length > 0 && pipeline.isIdentified }

    /// Seeks by byte offset, which is what the sources we support can actually
    /// do: TS resyncs to the next packet from anywhere, and the libavformat path
    /// restarts its probe at the new offset. Landing mid-structure is expected,
    /// and decoding resumes at the next keyframe.
    func seek(toFraction fraction: Double, completion: @escaping () -> Void) {
        let total = stream.length
        // The completion must fire on every path: the player holds its decode
        // gate shut until it does, so swallowing it here would freeze playback.
        guard total > 0 else { queue.async(execute: completion); return }
        let clamped = min(max(fraction, 0), 1)
        stream.seek(toByteOffset: Int64(Double(total) * clamped), completion: completion)
    }

    func selectAudioTrack(id: Int) {
        queue.async { self.pipeline.selectAudioTrack(id: id) }
    }

    /// On `queue`.
    private func ingest(_ data: Data) {
        guard !stopped, !failed else { return }
        pipeline.consume(data)
        // A recording in MPEG-TS can be measured from its own timestamps; a
        // live stream has no length to measure.
        if !timelineRequested, pipeline.format == .mpegTS, stream.length > 0 {
            timelineRequested = true
            measureTimeline()
            if growing { scheduleRemeasure() }
        }
    }

    /// On `queue`. Reports once and then goes quiet.
    private func fail(_ error: TStreamError) {
        guard !failed, !stopped else { return }
        failed = true
        TStreamDiagnostics.log("source: failed with \(error.localizedDescription)")
        onError?(error)
        delegate?.mediaSource(self, didFail: error)
    }
}

// Forward the demuxer's output to the player.
extension HTTPMediaSource: StreamDemuxerOutput {
    func demuxerDidParseVideoFormat(_ codec: VideoCodec, extradata: Data?, pixelAspect: PixelAspect?) {
        delegate?.mediaSource(self, didParseVideoFormat: codec, extradata: extradata, pixelAspect: pixelAspect)
    }
    func demuxerDidProduceVideo(_ data: Data, codec: VideoCodec, pts: UInt64, dts: UInt64, isKeyframe: Bool) {
        delegate?.mediaSource(self, didProduceVideo: data, codec: codec, pts: pts, dts: dts,
                              isKeyframe: isKeyframe)
    }
    func demuxerDidDetectAudioOnly() {
        delegate?.mediaSourceDidDetectAudioOnly(self)
    }
    func demuxerDidParseAudioFormat(_ format: AudioFormat) {
        delegate?.mediaSource(self, didParseAudioFormat: format)
    }
    func demuxerDidProduceAudio(_ unit: AccessUnit) {
        delegate?.mediaSource(self, didProduceAudio: unit)
    }
    func demuxerDidUpdateAudioTracks(_ tracks: [TStreamAudioTrack], selected: Int?) {
        delegate?.mediaSource(self, didUpdateAudioTracks: tracks, selected: selected)
    }
    func demuxerDidUpdateSubtitleTracks(_ tracks: [TStreamSubtitleTrack]) {
        delegate?.mediaSource(self, didUpdateSubtitleTracks: tracks)
    }
    func demuxerDidProduceSubtitle(_ cue: SubtitleCue) {
        delegate?.mediaSource(self, didProduceSubtitle: cue)
    }
    func demuxerDidFail(_ error: TStreamError) {
        fail(error)
    }
}

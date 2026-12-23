import Foundation

/// Fetches an HTTP resource and hands the bytes to a consumer, with the two
/// controls a media pipeline needs: backpressure, and restarting at a byte
/// offset for seeking.
///
/// This is the container-agnostic half of a source. What the bytes *mean* is
/// the demuxer's business, so both the hand-written TS path and the libavformat
/// path share this.
///
/// Every callback is delivered on the `queue` handed to `init`.
final class HTTPByteStream: NSObject {
    /// Freshly received bytes, in order.
    var onData: ((Data) -> Void)?
    /// The stream ended cleanly. Not called for a cancelled or replaced request.
    var onFinish: (() -> Void)?
    var onError: ((TStreamError) -> Void)?
    /// A new request has started at a byte offset, so anything buffered from
    /// before is stale. Fires before the first `onData` of the new segment.
    var onReset: (() -> Void)?

    private let httpURL: URL
    private let httpHeaders: [String: String]
    /// Credentials for an HTTP auth challenge. A pre-set `Authorization` header
    /// only covers Basic; a server that asks for Digest has to be answered, and
    /// answering needs the password rather than a header derived from it.
    private let credential: URLCredential?
    private let queue: DispatchQueue
    private lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    private let configuration: URLSessionConfiguration
    private var dataTask: URLSessionDataTask?
    private var failure: TStreamError?
    private var stopped = false
    private var paused = false

    /// How long a request may deliver nothing before it is given up on. Long
    /// enough for a tuner to lock and a transcoder to start.
    private static let stallTimeout: TimeInterval = 20
    /// Requests issued for this stream, counting retries and seeks. Only for
    /// the log, where an attempt that reports nothing is indistinguishable from
    /// one that was never made.
    private var attempt = 0
    /// Whether the one automatic retry has been spent. Not reset by a seek: a
    /// server that answers and sends nothing twice is not going to start.
    private var retriedEmptyResponse = false
    /// How long to wait before that retry. Long enough for a server to finish
    /// releasing the previous subscription, short enough not to feel like a
    /// hang.
    private static let emptyResponseRetryDelay = 0.75
    /// Body bytes delivered for the current request. Zero at the moment the
    /// connection drops says the server accepted the request and then sent
    /// nothing, which is a different problem from a stream that broke off.
    private var receivedBytes = 0
    /// Byte offset of the current request (0 for the initial, non-ranged fetch).
    private var rangeOffset: Int64 = 0
    /// When the current request started, and how long it has spent suspended
    /// by backpressure. Only for the log: they separate a slow server from a
    /// player that held the download back.
    private var requestStartedAt = Date()
    private var suspendedSince: Date?
    private var suspendedTotal: TimeInterval = 0

    /// A recording whose connection broke off is picked up again where it
    /// stopped, with a `Range` request, instead of ending playback. The usual
    /// cause is our own backpressure: a suspended task still runs its request
    /// timeout, so a pause longer than `stallTimeout` — the viewer pausing, or
    /// the decode buffer taking a while to drain at a low bitrate — ends in
    /// "The request timed out". Set while such a reconnect waits for `resume()`.
    private var reconnectOffset: Int64?
    /// Whether the current request continues an earlier one rather than
    /// starting the stream or a seek. Its bytes are appended without a reset,
    /// so a server that ignores `Range` must not be believed.
    private var isContinuation = false
    /// Reconnects in a row that brought no data. Reset by the first byte.
    private var reconnectsWithoutData = 0
    private static let maxReconnectsWithoutData = 3

    /// A file that is still being written (a recording in progress). Reaching
    /// the end of what exists is not the end of the stream: the stream waits a
    /// moment and asks for the bytes after the last one it has. Cleared once
    /// the writer is done, after which the next clean end finishes playback.
    private var followsGrowth = false
    /// How long to wait at the end of a growing file before asking again.
    private static let growthPollDelay = 0.5
    /// Whether playback has already run into the end of the growing file once.
    /// Reading at the writer's pace leaves no slack: every bit of network or
    /// writer jitter then shows as a stutter. The first time the stream catches
    /// up it holds back for a while, so the file gets a cushion of footage ahead
    /// of the read position, which then stays for as long as playback follows.
    private var caughtUp = false
    private static let growthCushion = 5.0

    /// Sets whether the resource is still growing. Turning it off lets the
    /// stream run to the end of the file and finish.
    func setFollowsGrowth(_ value: Bool) {
        queue.async {
            self.followsGrowth = value
            // The writer is done, but the file may have grown since it was last
            // looked at: read past the known end once more before finishing.
            if !value, self.chunked, !self.stopped,
               self.chunksInFlight.isEmpty, self.chunksReady.isEmpty {
                self.growthPollPending = false
                self.requestChunk(at: self.deliverOffset)
                self.nextChunkOffset = self.deliverOffset + Self.chunkSize
            }
        }
    }

    /// On `queue`. Waits, then continues the stream after the last byte seen.
    private func scheduleGrowthPoll(at offset: Int64) {
        dataTask = nil
        var delay = Self.growthPollDelay
        if !caughtUp {
            caughtUp = true
            delay = Self.growthCushion
            TStreamDiagnostics.log("source: caught up with the recording, holding back for a cushion")
        }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped, self.failure == nil, self.dataTask == nil else { return }
            if self.paused {
                self.reconnectOffset = offset
            } else {
                self.reconnect(at: offset)
            }
        }
    }

    // MARK: Parallel chunks (recordings)
    //
    // tvheadend serves a file at roughly the pace of a single connection, and
    // for an HD recording that is barely more than the bitrate: the buffer can
    // never get ahead, and every hiccup stalls the picture. A resource with a
    // length is therefore fetched as fixed-size ranges, several at a time, and
    // handed on strictly in order. Live streams have no length and keep the
    // single request.

    /// Whether this stream fetches in chunks. Set by the first response that
    /// reports a length, and kept from then on.
    private var chunked = false
    /// Chunks were not asked for (live TV, or a caller that wants one request),
    /// or the server answered a chunk with the whole file because it ignores
    /// `Range`: the stream stays a single request.
    private var chunkingRefused = false
    private static let chunkSize: Int64 = 1024 * 1024
    private static let maxChunksInFlight = 4
    /// Chunks requested or received but not yet handed on, at most.
    private static let maxChunksAhead = 8
    /// Next byte to hand on, and next chunk to ask for.
    private var deliverOffset: Int64 = 0
    private var nextChunkOffset: Int64 = 0
    private var chunksInFlight: [Int64: URLSessionDataTask] = [:]
    private var chunksReady: [Int64: Data] = [:]
    private var chunkRetries: [Int64: Int] = [:]
    private var growthPollPending = false
    private var finishedChunked = false
    /// For the throughput log.
    private var chunkLogBytes: Int64 = 0
    private var chunkLogSince = Date()

    /// Total length of the resource, learned from the first response. 0 until
    /// known, and a live stream never reports one. Written on `queue` but read
    /// from anywhere, so it takes a lock rather than a `queue.sync` (which would
    /// deadlock if ever read from `queue` itself).
    private var totalBytes: Int64 = 0
    private let totalBytesLock = NSLock()

    var length: Int64 {
        totalBytesLock.lock(); defer { totalBytesLock.unlock() }; return totalBytes
    }

    private func setLength(_ value: Int64) {
        totalBytesLock.lock(); totalBytes = value; totalBytesLock.unlock()
    }

    /// The response `Content-Type`, when the server sent one. Only a hint for
    /// container detection; the magic bytes are the authority. Confined to
    /// `queue`, like the rest of the response handling.
    private(set) var contentType: String?

    init(url: URL,
         headers: [String: String] = [:],
         credential: URLCredential? = nil,
         queue: DispatchQueue,
         configuration: URLSessionConfiguration = .default,
         followsGrowth: Bool = false,
         fetchesInChunks: Bool = false) {
        self.followsGrowth = followsGrowth
        self.chunkingRefused = !fetchesInChunks
        self.httpURL = url
        self.httpHeaders = headers
        self.credential = credential
        self.queue = queue
        // A live stream that goes quiet is dead, and the default minute of
        // patience is a minute of spinner before anything can react. This is the
        // gap between packets, not the length of the stream: continuous delivery
        // never trips it, and `timeoutIntervalForResource` — which does cap the
        // whole stream, and must stay at its default of days — is untouched.
        let timed = (configuration.copy() as? URLSessionConfiguration) ?? configuration
        timed.timeoutIntervalForRequest = Self.stallTimeout
        self.configuration = timed
        super.init()
    }

    func start() {
        queue.async {
            guard self.dataTask == nil, self.failure == nil, !self.stopped else { return }
            TStreamDiagnostics.log("source: started fetching \(self.httpURL.absoluteString)")
            self.startRequest(rangeOffset: 0)
        }
    }

    /// Restarts the download at `offset` using an HTTP `Range` header. The
    /// completion fires on `queue` after the new request has started, so the
    /// caller can use it as a barrier against in-flight pre-seek data.
    func seek(toByteOffset offset: Int64, completion: @escaping () -> Void) {
        queue.async {
            guard !self.stopped else { completion(); return }
            if self.chunked {
                self.resetChunks(at: max(0, offset))
                self.paused = false
                self.caughtUp = false
                self.onReset?()
                TStreamDiagnostics.log("source: seek to byte \(offset)")
                self.fillChunks()
                completion()
                return
            }
            self.dataTask?.cancel()
            self.dataTask = nil
            self.paused = false
            self.reconnectOffset = nil
            self.isContinuation = false
            self.caughtUp = false
            self.onReset?()
            self.startRequest(rangeOffset: max(0, offset))
            TStreamDiagnostics.log("source: seek to byte \(offset)")
            completion()
        }
    }

    /// Must be called on `queue`.
    private func startRequest(rangeOffset: Int64) {
        guard self.failure == nil, !self.stopped else { return }
        self.rangeOffset = rangeOffset
        self.receivedBytes = 0
        self.requestStartedAt = Date()
        self.suspendedSince = nil
        self.suspendedTotal = 0
        self.isContinuation = false
        var request = URLRequest(url: httpURL)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (field, value) in httpHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if rangeOffset > 0 {
            request.setValue("bytes=\(rangeOffset)-", forHTTPHeaderField: "Range")
        }
        attempt += 1
        TStreamDiagnostics.log(
            "source: request \(attempt)\(rangeOffset > 0 ? " from byte \(rangeOffset)" : "")")
        let task = session.dataTask(with: request)
        dataTask = task
        task.resume()
    }

    /// Reads `length` bytes at `offset` on the side, without touching the
    /// stream: for measuring a recording and finding where to seek. Goes through
    /// the same session so a Digest challenge is answered. Only a 206 counts —
    /// tvheadend answers some ranges with the whole file and 200. The
    /// completion runs on `queue`.
    func fetchRange(offset: Int64, length: Int, completion: @escaping (Data?) -> Void) {
        var request = URLRequest(url: httpURL)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (field, value) in httpHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
        let began = Date()
        let task = session.dataTask(with: request) { [weak self, queue] data, response, _ in
            TStreamDiagnostics.log(String(format: "source: range probe of %d bytes at %lld took %.2fs",
                                          data?.count ?? 0, offset, Date().timeIntervalSince(began)))
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let ok = status == 206 && (data?.count ?? 0) <= length
            // "bytes 0-99/12345": the size of the file now, which for a
            // recording still being written is more than it was at the start.
            if ok, let range = http?.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/"),
               let total = Int64(range[range.index(after: slash)...]) {
                queue.async { [weak self] in
                    guard let self, total > self.length else { return }
                    self.setLength(total)
                }
            }
            if !ok {
                TStreamDiagnostics.log("source: range probe at \(offset) got HTTP \(status), \(data?.count ?? 0) bytes")
            }
            queue.async { completion(ok ? data : nil) }
        }
        task.resume()
    }

    /// Backpressure: stop reading from the socket. The TCP receive window fills
    /// and the server stops sending. Without this a recording (served as fast as
    /// the connection allows, unlike a rate-limited live stream) floods the
    /// decoder and the decoded-frame queues grow until the app is OOM-killed.
    func pause() {
        queue.async {
            if self.chunked {
                self.paused = true
                return
            }
            guard !self.stopped, !self.paused, let task = self.dataTask else { return }
            self.paused = true
            self.suspendedSince = Date()
            task.suspend()
        }
    }

    /// Resume once the consumer has drained its buffer back down.
    func resume() {
        queue.async {
            guard !self.stopped, self.paused else { return }
            self.paused = false
            if self.chunked {
                self.fillChunks()
                return
            }
            if let since = self.suspendedSince {
                self.suspendedTotal += Date().timeIntervalSince(since)
                self.suspendedSince = nil
            }
            if let offset = self.reconnectOffset {
                self.reconnectOffset = nil
                self.reconnect(at: offset)
            } else {
                self.dataTask?.resume()
            }
        }
    }

    /// On `queue`. Continues the stream at `offset` without an `onReset`: the
    /// consumer gets the next byte after the last one it saw.
    private func reconnect(at offset: Int64) {
        TStreamDiagnostics.log("source: reconnecting at byte \(offset)")
        startRequest(rangeOffset: offset)
        isContinuation = true
    }

    func stop() {
        queue.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.onData = nil
            self.onFinish = nil
            self.onError = nil
            self.onReset = nil
            self.dataTask?.cancel()
            self.dataTask = nil
            for task in self.chunksInFlight.values { task.cancel() }
            self.chunksInFlight.removeAll()
            self.chunksReady.removeAll()
            // URLSession holds a strong reference to its delegate until it is
            // invalidated, so cancel it on the queue before any completion
            // callback can deliver buffered data after stop().
            self.session.invalidateAndCancel()
        }
    }

    // MARK: - Chunks (on `queue`)

    private func resetChunks(at offset: Int64) {
        for task in chunksInFlight.values { task.cancel() }
        chunksInFlight.removeAll()
        chunksReady.removeAll()
        chunkRetries.removeAll()
        deliverOffset = offset
        nextChunkOffset = offset
        growthPollPending = false
        finishedChunked = false
        chunkLogBytes = 0
        chunkLogSince = Date()
    }

    /// Ask for more chunks while there is room, within the known length.
    private func fillChunks() {
        guard chunked, !stopped, failure == nil, !paused else { return }
        while chunksInFlight.count < Self.maxChunksInFlight,
              chunksInFlight.count + chunksReady.count < Self.maxChunksAhead,
              nextChunkOffset < length {
            requestChunk(at: nextChunkOffset)
            nextChunkOffset += Self.chunkSize
        }
        checkChunkEnd()
    }

    private func requestChunk(at offset: Int64) {
        var request = URLRequest(url: httpURL)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (field, value) in httpHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.setValue("bytes=\(offset)-\(offset + Self.chunkSize - 1)", forHTTPHeaderField: "Range")
        var task: URLSessionDataTask!
        task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async {
                self.handleChunk(at: offset, task: task, data: data, response: response, error: error)
            }
        }
        chunksInFlight[offset] = task
        task.resume()
    }

    private func handleChunk(at offset: Int64, task: URLSessionDataTask,
                             data: Data?, response: URLResponse?, error: Error?) {
        // A chunk dropped by a seek, a stop or an end found earlier.
        guard chunked, !stopped, failure == nil, chunksInFlight[offset] === task else { return }
        chunksInFlight[offset] = nil
        if let error, (error as NSError).code != NSURLErrorCancelled {
            let tries = (chunkRetries[offset] ?? 0) + 1
            guard tries <= 3 else {
                fail(.transport(error.localizedDescription))
                return
            }
            chunkRetries[offset] = tries
            TStreamDiagnostics.log("source: chunk at \(offset) failed (\(error.localizedDescription)), retry \(tries)")
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.chunked, !self.stopped, offset >= self.deliverOffset,
                      self.chunksInFlight[offset] == nil, self.chunksReady[offset] == nil else { return }
                self.requestChunk(at: offset)
            }
            return
        }
        chunkRetries[offset] = nil
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let body = data ?? Data()
        switch status {
        case 206:
            if let range = http?.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/"),
               let total = Int64(range[range.index(after: slash)...]), total > length {
                setLength(total)
            }
            if !body.isEmpty { chunksReady[offset] = body }
            if Int64(body.count) < Self.chunkSize {
                // The end of the file as it is now. Anything asked for beyond
                // it would leave a hole, so drop it and continue from here.
                let end = offset + Int64(body.count)
                dropChunks(after: offset)
                nextChunkOffset = end
                if end > length { setLength(end) }
            }
        case 416:
            // Nothing at this offset yet.
            dropChunks(after: offset - 1)
            nextChunkOffset = offset
        case 200 where (http?.expectedContentLength ?? 0) <= offset:
            // tvheadend's way of saying 416 at the very end of the file.
            dropChunks(after: offset - 1)
            nextChunkOffset = offset
        case 200 where deliverOffset == 0 && receivedBytes == 0:
            // Nothing handed on yet, so nothing is lost by going back to one
            // plain request for the whole file.
            TStreamDiagnostics.log("source: the server ignores ranges, fetching in one piece")
            for task in chunksInFlight.values { task.cancel() }
            chunksInFlight.removeAll()
            chunksReady.removeAll()
            chunked = false
            chunkingRefused = true
            startRequest(rangeOffset: 0)
            return
        case 200:
            fail(.transport("the server can't resume a recording mid-file"))
            return
        default:
            fail(.transport("HTTP \(status)"))
            return
        }
        deliverChunks()
        fillChunks()
    }

    private func dropChunks(after offset: Int64) {
        for (key, task) in chunksInFlight where key > offset {
            task.cancel()
            chunksInFlight[key] = nil
        }
        for key in chunksReady.keys where key > offset { chunksReady[key] = nil }
    }

    /// Hand on everything that is next in line.
    private func deliverChunks() {
        while let data = chunksReady.removeValue(forKey: deliverOffset) {
            deliverOffset += Int64(data.count)
            receivedBytes += data.count
            chunkLogBytes += Int64(data.count)
            onData?(data)
            guard chunked, !stopped else { return }
        }
        if chunkLogBytes >= 8 * Self.chunkSize {
            let seconds = max(0.001, Date().timeIntervalSince(chunkLogSince))
            TStreamDiagnostics.log(String(format: "source: chunks at %.1f Mbit/s, %d in flight",
                                          Double(chunkLogBytes) * 8 / seconds / 1_000_000,
                                          chunksInFlight.count))
            chunkLogBytes = 0
            chunkLogSince = Date()
        }
    }

    /// Everything that exists has been handed on: finish, or for a file still
    /// being written, look again shortly.
    private func checkChunkEnd() {
        guard chunked, chunksInFlight.isEmpty, chunksReady.isEmpty,
              deliverOffset >= length, !finishedChunked else { return }
        guard followsGrowth else {
            finishedChunked = true
            onFinish?()
            return
        }
        guard !growthPollPending else { return }
        growthPollPending = true
        var delay = Self.growthPollDelay
        if !caughtUp {
            caughtUp = true
            delay = Self.growthCushion
            TStreamDiagnostics.log("source: caught up with the recording, holding back for a cushion")
        }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.chunked, !self.stopped, self.growthPollPending else { return }
            self.growthPollPending = false
            guard self.chunksInFlight.isEmpty, self.chunksReady.isEmpty else { return }
            // Ask past the known end; the answer tells how far the file has got.
            self.requestChunk(at: self.deliverOffset)
            self.nextChunkOffset = self.deliverOffset + Self.chunkSize
        }
    }

    private func fail(_ error: TStreamError) {
        guard failure == nil, !stopped else { return }
        failure = error
        onError?(error)
    }
}

extension HTTPByteStream: URLSessionDataDelegate {
    /// Answers Basic and Digest challenges with the credentials the caller gave
    /// us. Without this a Digest-only server refuses the request and hangs up:
    /// it sends `401` with `Connection: Close` and closes before the response is
    /// read, which surfaces as a lost connection rather than as an auth failure.
    ///
    /// Only the first attempt is answered. Retrying wrong credentials loops, and
    /// letting the 401 through instead turns a hang into a clear "HTTP 401".
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodHTTPBasic,
             NSURLAuthenticationMethodHTTPDigest,
             NSURLAuthenticationMethodDefault:
            guard let credential, challenge.previousFailureCount == 0 else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            TStreamDiagnostics.log(
                "source: answering an auth challenge (\(challenge.protectionSpace.authenticationMethod))")
            completionHandler(.useCredential, credential)
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.async {
            // Drop bytes from a task we've already replaced (e.g. after a seek).
            guard self.failure == nil, !self.stopped, dataTask == self.dataTask else { return }
            if self.receivedBytes == 0 {
                TStreamDiagnostics.log("source: first \(data.count) bytes arrived")
            }
            self.reconnectsWithoutData = 0
            self.receivedBytes += data.count
            self.onData?(data)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        // A growing file that has been read to its end answers a request for
        // the next byte with 416. That means "nothing new yet", not failure.
        if let http = response as? HTTPURLResponse, http.statusCode == 416 {
            let offset = rangeOffset
            let grows = queue.sync { followsGrowth }
            if grows {
                queue.async { [weak self] in self?.scheduleGrowthPoll(at: offset) }
                completionHandler(.cancel)
                return
            }
        }
        // 200 (full) and 206 (partial, from a Range request) are both fine.
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            queue.async { [weak self] in self?.fail(.transport("HTTP \(http.statusCode)")) }
            completionHandler(.cancel)
            return
        }
        // A continuation answered from the start of the file would splice the
        // beginning of the recording into the middle of it.
        if let http = response as? HTTPURLResponse, http.statusCode != 206 {
            let (continuing, offset, grows) = queue.sync { (isContinuation, rangeOffset, followsGrowth) }
            // tvheadend answers a range that starts at the very end of the file
            // with the whole file and 200 rather than 416. A full length no
            // larger than where we are means there is simply nothing new yet.
            let whole = response.expectedContentLength
            if continuing, whole <= offset {
                TStreamDiagnostics.log(
                    "source: HTTP \(http.statusCode) at byte \(offset) of \(whole): end of file")
                queue.async { [weak self] in
                    guard let self else { return }
                    if grows {
                        self.scheduleGrowthPoll(at: offset)
                    } else {
                        self.dataTask = nil
                        self.onFinish?()
                    }
                }
                completionHandler(.cancel)
                return
            }
            if continuing {
                queue.async { [weak self] in
                    self?.fail(.transport("the server can't resume a recording mid-file"))
                }
                completionHandler(.cancel)
                return
            }
        }
        // A recording: switch to parallel chunks from where this request starts.
        // This request is dropped before its body; the chunks fetch it instead.
        if response.expectedContentLength > 0 {
            let (continuing, refused) = queue.sync { (isContinuation, chunkingRefused) }
            if !continuing, !refused {
                let expected = response.expectedContentLength
                let mime = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
                queue.async { [weak self] in
                    guard let self, !self.stopped, self.dataTask == dataTask else { return }
                    self.dataTask = nil
                    let start = self.rangeOffset
                    self.setLength(start + expected)
                    if let mime { self.contentType = mime }
                    TStreamDiagnostics.log(
                        "source: \(start + expected) bytes, content type \(mime ?? "none"); fetching in parallel chunks")
                    self.chunked = true
                    self.resetChunks(at: start)
                    self.fillChunks()
                }
                completionHandler(.cancel)
                return
            }
        }
        // expectedContentLength is the length of *this* response: for a ranged
        // request that's the remainder, so add the offset to get the total.
        let expected = response.expectedContentLength
        let mime = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        queue.async { [weak self] in
            guard let self else { return }
            if expected > 0 { self.setLength(self.rangeOffset + expected) }
            if let mime { self.contentType = mime }
            TStreamDiagnostics.log(
                "source: HTTP \(status), content type \(mime ?? "none"), "
                + "length \(expected > 0 ? String(expected) : "unknown")")
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.async { [weak self] in
            // Ignore completion of a task we've already replaced (seek/cancel).
            guard let self, !self.stopped, task == self.dataTask else { return }
            if let error, (error as NSError).code != NSURLErrorCancelled {
                TStreamDiagnostics.log(
                    "source: request \(self.attempt) ended after \(self.receivedBytes) bytes")
                // A recording that was already playing: carry on from the
                // byte after the last one delivered. Only a finite resource
                // can be resumed like that; a live stream has no offsets.
                let position = self.rangeOffset + Int64(self.receivedBytes)
                let total = self.length
                if total > 0, position > 0, position < total,
                   self.reconnectsWithoutData < Self.maxReconnectsWithoutData {
                    self.reconnectsWithoutData += 1
                    self.dataTask = nil
                    TStreamDiagnostics.log(
                        "source: connection lost at byte \(position) — \(error.localizedDescription)")
                    if self.paused {
                        self.reconnectOffset = position
                    } else {
                        self.reconnect(at: position)
                    }
                    return
                }
                // The server answered and then dropped the connection without
                // ever sending a byte of media. That is not a network fault to
                // retry blindly: the request was accepted and the stream behind
                // it failed to start — a tuner already in use, a service that
                // cannot be subscribed, or a profile that cannot carry this
                // channel. Say so, because "the network connection was lost"
                // sends everyone looking in the wrong place.
                if self.receivedBytes == 0 {
                    TStreamDiagnostics.log(
                        "source: the server sent no data before closing — \(error.localizedDescription)")
                    // Tuning takes a moment to become possible again: a server
                    // still releasing the previous subscription answers and then
                    // drops the connection, and the same request a moment later
                    // succeeds. Worth exactly one retry — after that the refusal
                    // is real and the caller should hear about it.
                    if !self.retriedEmptyResponse {
                        self.retriedEmptyResponse = true
                        self.dataTask = nil
                        let offset = self.rangeOffset
                        TStreamDiagnostics.log("source: retrying once")
                        self.queue.asyncAfter(deadline: .now() + Self.emptyResponseRetryDelay) {
                            [weak self] in self?.startRequest(rangeOffset: offset)
                        }
                        return
                    }
                    self.fail(.transport("the server accepted the request but sent no stream"))
                    return
                }
                self.fail(.transport(error.localizedDescription))
                return
            }
            let elapsed = Date().timeIntervalSince(self.requestStartedAt)
            let active = max(0.001, elapsed - self.suspendedTotal)
            TStreamDiagnostics.log(String(
                format: "source: request %d done, %d bytes in %.1fs (%.1fs held back), %.1f Mbit/s while running",
                self.attempt, self.receivedBytes, elapsed, self.suspendedTotal,
                Double(self.receivedBytes) * 8 / active / 1_000_000))
            if self.followsGrowth {
                self.scheduleGrowthPoll(at: self.rangeOffset + Int64(self.receivedBytes))
                return
            }
            self.onFinish?()
        }
    }
}

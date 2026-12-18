import XCTest
@testable import TStreamKit

/// Serves `body` honouring closed `Range` requests, or with `ignoresRange` the
/// whole file every time, the way a server without range support would.
final class RangeURLProtocol: URLProtocol {
    static var body = Data()
    static var ignoresRange = false
    private static let lock = NSLock()
    private static var _ranges: [String?] = []
    static var ranges: [String?] { lock.lock(); defer { lock.unlock() }; return _ranges }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let range = request.value(forHTTPHeaderField: "Range")
        Self.lock.lock(); Self._ranges.append(range); Self.lock.unlock()
        let url = request.url!
        let total = Self.body.count
        if !Self.ignoresRange, let range, range.hasPrefix("bytes=") {
            let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(parts[0]) ?? 0
            let end = min(parts.count > 1 ? Int(parts[1]) ?? total - 1 : total - 1, total - 1)
            guard start < total else {
                let response = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Range": "bytes */\(total)"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let slice = Self.body.subdata(in: start..<(end + 1))
            let response = HTTPURLResponse(
                url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(slice.count)",
                               "Content-Range": "bytes \(start)-\(end)/\(total)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: slice)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": "\(total)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset() {
        lock.lock(); _ranges = []; lock.unlock()
        ignoresRange = false
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RangeURLProtocol.self]
        return config
    }
}

final class HTTPChunkTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.chunks")

    override func setUp() {
        RangeURLProtocol.reset()
        // Three and a half chunks, so the last one is short.
        RangeURLProtocol.body = Data((0..<(3 * 1_048_576 + 524_288)).map { UInt8($0 % 251) })
    }

    private func run(_ stream: HTTPByteStream) -> (Data, Bool, TStreamError?) {
        var received = Data()
        var finished = false
        var error: TStreamError?
        let done = expectation(description: "finished")
        stream.onData = { received.append($0) }
        stream.onFinish = { finished = true; done.fulfill() }
        stream.onError = { error = $0; done.fulfill() }
        stream.start()
        wait(for: [done], timeout: 5)
        stream.stop()
        return (received, finished, error)
    }

    func testRecordingArrivesInOrderFromParallelChunks() {
        let stream = HTTPByteStream(url: URL(string: "http://tvh.test/dvrfile/abc")!, queue: queue,
                                    configuration: RangeURLProtocol.configuration(),
                                    fetchesInChunks: true)
        let (received, finished, error) = run(stream)
        XCTAssertNil(error)
        XCTAssertTrue(finished)
        XCTAssertEqual(received, RangeURLProtocol.body)
        let chunkRanges = RangeURLProtocol.ranges.compactMap { $0 }
        XCTAssertEqual(chunkRanges.count, 4)
        XCTAssertTrue(chunkRanges.contains("bytes=3145728-4194303"))
    }

    func testServerThatIgnoresRangesFallsBackToOneRequest() {
        RangeURLProtocol.ignoresRange = true
        let stream = HTTPByteStream(url: URL(string: "http://tvh.test/dvrfile/abc")!, queue: queue,
                                    configuration: RangeURLProtocol.configuration(),
                                    fetchesInChunks: true)
        let (received, finished, error) = run(stream)
        XCTAssertNil(error)
        XCTAssertTrue(finished)
        XCTAssertEqual(received, RangeURLProtocol.body)
    }
}

import Network
import XCTest
@testable import Newexplorer

/// Build 75 (NX075-06): remote audio and video play through a local proxy that reads only the byte ranges
/// the player asks for, keeps at most 32 MiB in memory and writes nothing to disk.
final class RemoteMediaProxyTests: XCTestCase {
    private static let eightGiB: Int64 = 8 * 1024 * 1024 * 1024

    /// A file that exists only as a formula, so an 8 GiB file costs nothing.
    private final class VirtualSource: RemoteByteSource, @unchecked Sendable {
        let size: Int64
        private let lock = NSLock()
        private var revision = "rev-1"
        private var reads = 0
        private var blockReads = false
        private(set) var readStarted: XCTestExpectation?
        private(set) var cancelledAt: TimeInterval?

        init(size: Int64) { self.size = size }

        static func byte(at offset: Int64) -> UInt8 { UInt8(truncatingIfNeeded: offset &* 31 &+ 7) }

        func block(started: XCTestExpectation) {
            lock.withLock {
                blockReads = true
                readStarted = started
            }
        }
        func changeRevision(_ value: String) { lock.withLock { revision = value } }
        var readCount: Int { lock.withLock { reads } }
        var cancelled: TimeInterval? { lock.withLock { cancelledAt } }

        func describe() async throws -> (size: Int64, revision: String) {
            (size, lock.withLock { revision })
        }

        func read(offset: Int64, length: Int, revision asked: String) async throws -> RemoteChunk {
            let (blocking, started, now) = lock.withLock { () -> (Bool, XCTestExpectation?, String) in
                reads += 1
                return (blockReads, readStarted, revision)
            }
            if blocking {
                started?.fulfill()
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    lock.withLock { cancelledAt = ProcessInfo.processInfo.systemUptime }
                    throw error
                }
            }
            let count = Int(max(0, min(Int64(length), size - offset)))
            var data = Data(count: count)
            data.withUnsafeMutableBytes { raw in
                for i in 0..<count { raw[i] = Self.byte(at: offset + Int64(i)) }
            }
            return RemoteChunk(data: data, size: size, revision: now)
        }
    }

    private func get(_ url: URL, method: String = "GET", range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpMethod = method
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: req)
        return (data, response as! HTTPURLResponse)
    }

    private func expected(_ offset: Int64, _ count: Int) -> Data {
        Data((0..<count).map { VirtualSource.byte(at: offset + Int64($0)) })
    }

    private func temporaryFileCount() -> Int {
        let dir = FileManager.default.temporaryDirectory
        return (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects.count) ?? 0
    }

    // (a) An 8 GiB file: HEAD, the first 64 KiB and the end, within 32 MiB of memory and no disk.
    func testEightGiBFileIsServedByRangeWithinTheMemoryCap() async throws {
        let filesBefore = temporaryFileCount()
        let source = VirtualSource(size: Self.eightGiB)
        let proxy = RemoteMediaProxy()
        let url = try await proxy.url(for: source, name: "Holiday film.mp4")
        XCTAssertEqual(url.host, "127.0.0.1")

        let (_, head) = try await get(url, method: "HEAD")
        XCTAssertEqual(head.statusCode, 200)
        XCTAssertEqual(head.value(forHTTPHeaderField: "Content-Length"), "\(Self.eightGiB)")
        XCTAssertEqual(head.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(head.value(forHTTPHeaderField: "Content-Type"), "video/mp4")

        let (start, first) = try await get(url, range: "bytes=0-65535")
        XCTAssertEqual(first.statusCode, 206)
        XCTAssertEqual(first.value(forHTTPHeaderField: "Content-Range"), "bytes 0-65535/\(Self.eightGiB)")
        XCTAssertEqual(start, expected(0, 65_536))

        let tailStart = Self.eightGiB - 100_000
        let (tail, last) = try await get(url, range: "bytes=\(tailStart)-")
        XCTAssertEqual(last.statusCode, 206)
        XCTAssertEqual(tail, expected(tailStart, 100_000))

        let (suffix, _) = try await get(url, range: "bytes=-10")
        XCTAssertEqual(suffix, expected(Self.eightGiB - 10, 10))

        // A range across a block boundary is joined from two blocks.
        let edge = Int64(BoundedBlockCache.blockSize) - 5
        let (across, _) = try await get(url, range: "bytes=\(edge)-\(edge + 9)")
        XCTAssertEqual(across, expected(edge, 10))

        let peak = await proxy.cache.peakBytes
        XCTAssertLessThanOrEqual(peak, BoundedBlockCache.defaultCapacity)
        XCTAssertEqual(temporaryFileCount(), filesBefore, "The proxy must not write to disk.")
        await proxy.stop()
    }

    func testSeekingAcrossManyBlocksStaysWithinTheMemoryCap() async throws {
        let source = VirtualSource(size: Self.eightGiB)
        let proxy = RemoteMediaProxy()
        let url = try await proxy.url(for: source, name: "movie.mov")
        for step in 0..<48 {
            let offset = Int64(step) * (Self.eightGiB / 48)
            let (data, http) = try await get(url, range: "bytes=\(offset)-\(offset + 15)")
            XCTAssertEqual(http.statusCode, 206)
            XCTAssertEqual(data, expected(offset, 16))
        }
        let peak = await proxy.cache.peakBytes
        let kept = await proxy.cache.keptBytes
        XCTAssertLessThanOrEqual(peak, BoundedBlockCache.defaultCapacity)
        XCTAssertLessThanOrEqual(kept, BoundedBlockCache.defaultCapacity)
        // A block read again soon after is served from memory.
        let readsBefore = source.readCount
        _ = try await get(url, range: "bytes=\(Self.eightGiB / 48 * 47)-\(Self.eightGiB / 48 * 47 + 3)")
        XCTAssertEqual(source.readCount, readsBefore)
        await proxy.stop()
    }

    // (b) The player closing its socket mid-read cancels the read from the server within 250 ms.
    func testClosingTheSocketCancelsTheUpstreamReadQuickly() async throws {
        let source = VirtualSource(size: 10 * 1024 * 1024)
        let proxy = RemoteMediaProxy()
        let url = try await proxy.url(for: source, name: "clip.mp4")
        let started = expectation(description: "read started")
        source.block(started: started)

        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(url.port!))!, using: .tcp)
        connection.start(queue: .global())
        let request = "GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-1023\r\n\r\n"
        connection.send(content: Data(request.utf8), completion: .idempotent)
        await fulfillment(of: [started], timeout: 5)

        let closed = ProcessInfo.processInfo.systemUptime
        connection.cancel()
        let deadline = Date().addingTimeInterval(2)
        while source.cancelled == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let cancelled = try XCTUnwrap(source.cancelled, "The read from the server was not cancelled.")
        XCTAssertLessThan(cancelled - closed, 0.25)
        await proxy.stop()
    }

    func testStoppingTheProxyCancelsReadsQuickly() async throws {
        let source = VirtualSource(size: 10 * 1024 * 1024)
        let proxy = RemoteMediaProxy()
        let url = try await proxy.url(for: source, name: "clip.mp4")
        let started = expectation(description: "read started")
        source.block(started: started)
        let request = Task { try? await self.get(url, range: "bytes=0-99") }
        await fulfillment(of: [started], timeout: 5)
        let stopped = ProcessInfo.processInfo.systemUptime
        await proxy.stop()
        let deadline = Date().addingTimeInterval(2)
        while source.cancelled == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let cancelled = try XCTUnwrap(source.cancelled)
        XCTAssertLessThan(cancelled - stopped, 0.25)
        request.cancel()
    }

    // (c) A file that changes while it plays gives an error, never bytes of the new version.
    func testRevisionChangeMidStreamIsAnErrorNotStaleBytes() async throws {
        let source = VirtualSource(size: 4 * 1024 * 1024)
        let proxy = RemoteMediaProxy()
        let url = try await proxy.url(for: source, name: "song.m4a")
        let (first, ok) = try await get(url, range: "bytes=0-99")
        XCTAssertEqual(ok.statusCode, 206)
        XCTAssertEqual(first, expected(0, 100))

        source.changeRevision("rev-2")
        let blockTwo = Int64(BoundedBlockCache.blockSize) * 2
        let (_, changed) = try await get(url, range: "bytes=\(blockTwo)-\(blockTwo + 99)")
        XCTAssertEqual(changed.statusCode, 409)
        // Once changed, even the part already read is refused, so two versions are never joined.
        let (_, again) = try await get(url, range: "bytes=0-99")
        XCTAssertEqual(again.statusCode, 409)
        await proxy.stop()
    }

    // (d) A range past the end of the file.
    func testRangePastTheEndIs416() async throws {
        let source = VirtualSource(size: 1000)
        let proxy = RemoteMediaProxy()
        let url = try await proxy.url(for: source, name: "a.mp3")
        let (_, http) = try await get(url, range: "bytes=1000-")
        XCTAssertEqual(http.statusCode, 416)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Range"), "bytes */1000")
        await proxy.stop()
    }

    func testOnlyAddressesTheProxyHandedOutAreAnswered() async throws {
        let source = VirtualSource(size: 1000)
        let proxy = RemoteMediaProxy()
        let url = try await proxy.url(for: source, name: "a.mp4")
        let parts = url.path.split(separator: "/")
        XCTAssertEqual(parts[0].count, 32, "The path token is 128 bits.")
        var other = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        other.path = "/" + String(repeating: "0", count: 32) + "/" + parts[1] + "/" + parts[2]
        let (_, wrongToken) = try await get(other.url!)
        XCTAssertEqual(wrongToken.statusCode, 404)
        other.path = "/" + parts[0] + "/unknown/" + parts[2]
        let (_, wrongItem) = try await get(other.url!)
        XCTAssertEqual(wrongItem.statusCode, 404)
        let (_, post) = try await get(url, method: "POST")
        XCTAssertEqual(post.statusCode, 405)
        await proxy.stop()
    }

    func testRangeHeaderParsing() {
        XCTAssertEqual(MediaRangeAnswer.parse(nil, size: 100), .whole)
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=0-9", size: 100), .part(start: 0, end: 9))
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=90-", size: 100), .part(start: 90, end: 99))
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=90-500", size: 100), .part(start: 90, end: 99))
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=-5", size: 100), .part(start: 95, end: 99))
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=-500", size: 100), .part(start: 0, end: 99))
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=100-", size: 100), .unsatisfiable)
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=0-", size: 0), .unsatisfiable)
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=-0", size: 100), .unsatisfiable)
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=5-1", size: 100), .whole)
        XCTAssertEqual(MediaRangeAnswer.parse("bytes=0-1,5-6", size: 100), .whole)
        XCTAssertEqual(MediaRangeAnswer.parse("items=0-1", size: 100), .whole)
    }

    func testRequestHeadIsRead() {
        let head = Data("GET /abc/def/x.mp4 HTTP/1.1\r\nHost: 127.0.0.1\r\nrange: bytes=0-1".utf8)
        let request = MediaProxyRequest(head: head)
        XCTAssertEqual(request?.method, "GET")
        XCTAssertEqual(request?.path, "/abc/def/x.mp4")
        XCTAssertEqual(request?.range, "bytes=0-1")
        XCTAssertNil(MediaProxyRequest(head: Data("nonsense".utf8)))
    }

    func testOneBlockAskedForTwiceIsReadOnce() async throws {
        let cache = BoundedBlockCache()
        let counter = Counter()
        let key = MediaBlockKey(item: "a", index: 0)
        let fetch: @Sendable () async throws -> Data = {
            await counter.bump()
            try await Task.sleep(nanoseconds: 50_000_000)
            return Data([1, 2, 3])
        }
        let results = try await withThrowingTaskGroup(of: Data.self) { group -> [Data] in
            group.addTask { try await cache.block(key, fetch: fetch) }
            group.addTask { try await cache.block(key, fetch: fetch) }
            var all: [Data] = []
            for try await data in group { all.append(data) }
            return all
        }
        XCTAssertEqual(results, [Data([1, 2, 3]), Data([1, 2, 3])])
        let count = await counter.value
        XCTAssertEqual(count, 1)
    }

    func testTheCacheNeverHoldsMoreThanItsCap() async throws {
        let cache = BoundedBlockCache(capacity: 4 * BoundedBlockCache.blockSize)
        for index in 0..<20 {
            _ = try await cache.block(MediaBlockKey(item: "a", index: Int64(index))) {
                Data(count: BoundedBlockCache.blockSize)
            }
        }
        let peak = await cache.peakBytes
        let kept = await cache.keptBytes
        XCTAssertLessThanOrEqual(peak, 4 * BoundedBlockCache.blockSize)
        XCTAssertLessThanOrEqual(kept, 4 * BoundedBlockCache.blockSize)
        await cache.dropKept()
        let afterWarning = await cache.keptBytes
        XCTAssertEqual(afterWarning, 0)
    }

    private actor Counter {
        var value = 0
        func bump() { value += 1 }
    }
}

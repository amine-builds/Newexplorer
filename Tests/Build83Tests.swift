import Network
import XCTest
@testable import Newexplorer

/// Answers every request on this iPhone with an empty 200, as a Companion or as another WebDAV server. Enough to connect.
private final class QuietServer: @unchecked Sendable {
    private let listener: NWListener
    private let answer: Data

    init(companion: Bool) throws {
        answer = Data(("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n"
            + (companion ? "X-NewExplorer-Companion: 1\r\n" : "") + "\r\n").utf8)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [answer] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                connection.send(content: answer, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw ExplorerError("listener did not start")
        }
        return port
    }

    func stop() { listener.cancel() }
}

/// Build 83: the size of a copy's pieces over Wi-Fi (NX083-01) and the transfer bar (NX083-02). The real copy functions are tested in
/// Build38Tests (upload on a slow link) and Build58Tests (download with a piece that gets no answer).
final class Build83Tests: XCTestCase {
    private let kib = 1024
    private let mib = 1024 * 1024

    private func sizes(top: Int = 4 << 20, connections: Int = 4, fixed: Bool = false, key: String? = nil,
                       memory: NXPieceMemory = NXPieceMemory(), now: TimeInterval = 0) -> NXPieceSizes {
        NXPieceSizes(top: top, connections: connections, fixed: fixed, key: key, memory: memory, now: now)
    }

    /// One full piece of the current size, answered after `seconds`. Returns the size of the next piece.
    @discardableResult
    private func answer(_ sizes: NXPieceSizes, _ seconds: TimeInterval) -> Int {
        let cut = sizes.cut(onWiFi: true)
        sizes.answered(cut, bytes: cut.size, seconds: seconds, attempt: 1)
        return sizes.cut(onWiFi: true).size
    }

    // MARK: 1. The rule

    func testFourQuickAnswersInARowGiveTheNextSizeUpToThePlans() {
        let sizes = sizes()
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 128 * kib)
        for next in [256 * kib, 512 * kib, mib, 2 * mib, 4 * mib, 4 * mib] {
            let before = sizes.cut(onWiFi: true).size
            for _ in 0..<3 { XCTAssertEqual(answer(sizes, 0.5), before, "three aren't enough") }
            XCTAssertEqual(answer(sizes, 0.5), next)
        }
    }

    func testAnAnswerThatIsntQuickStartsTheCountAgain() {
        let sizes = sizes()
        for seconds in [0.5, 0.5, 0.5, 1.0] { XCTAssertEqual(answer(sizes, seconds), 128 * kib) }
        for _ in 0..<3 { XCTAssertEqual(answer(sizes, 0.5), 128 * kib, "the 1.0 s broke the row") }
        XCTAssertEqual(answer(sizes, 0.5), 256 * kib)
        XCTAssertEqual(answer(sizes, 0.75), 256 * kib, "0.75 s isn't quick any more")
        XCTAssertEqual(answer(sizes, 2.5), 256 * kib, "2.5 s isn't slow yet")
    }

    func testASlowAnswerGivesTheNextSmallerSizeAndNeverLessThan128KiB() {
        let sizes = sizes()
        for _ in 0..<8 { answer(sizes, 0.5) }
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 512 * kib)
        for next in [256 * kib, 128 * kib, 128 * kib] { XCTAssertEqual(answer(sizes, 2.6), next) }
    }

    func testNoAnswerGoesBackTo128KiB() {
        let sizes = sizes()
        for _ in 0..<20 { answer(sizes, 0.5) }
        let cut = sizes.cut(onWiFi: true)
        XCTAssertEqual(cut.size, 4 * mib)
        sizes.noAnswer(cut, attempt: 1)
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 128 * kib)
        XCTAssertTrue(sizes.isTooLarge(cut.size, onWiFi: true), "the large piece isn't sent again as a whole")
        XCTAssertFalse(sizes.isTooLarge(128 * kib, onWiFi: true))
        XCTAssertFalse(sizes.isTooLarge(cut.size, onWiFi: false), "over the cable it is")
    }

    func testOnlyTheFirstTryOfPiecesWithTheCurrentSizeCounts() {
        let sizes = sizes()
        let old = sizes.cut(onWiFi: true)
        for _ in 0..<4 { answer(sizes, 0.5) }
        let now = sizes.cut(onWiFi: true)
        XCTAssertEqual(now.size, 256 * kib)
        for _ in 0..<3 { answer(sizes, 0.5) }
        // Another size.
        sizes.answered(old, bytes: old.size, seconds: 0.1, attempt: 1)
        sizes.answered(old, bytes: old.size, seconds: 9, attempt: 1)
        sizes.noAnswer(old, attempt: 1)
        // A second try.
        sizes.answered(now, bytes: now.size, seconds: 0.1, attempt: 2)
        sizes.answered(now, bytes: now.size, seconds: 9, attempt: 2)
        sizes.noAnswer(now, attempt: 2)
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 256 * kib)
        XCTAssertEqual(answer(sizes, 0.5), 512 * kib, "and the three before still count")
    }

    func testAShortLastPieceNeverGivesALargerSize() {
        let sizes = sizes()
        let cut = sizes.cut(onWiFi: true)
        for _ in 0..<8 { sizes.answered(cut, bytes: cut.size - 1, seconds: 0.1, attempt: 1) }
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 128 * kib)
        for _ in 0..<4 { answer(sizes, 0.5) }
        sizes.answered(sizes.cut(onWiFi: true), bytes: 10, seconds: 2.6, attempt: 1)
        XCTAssertEqual(sizes.cut(onWiFi: true).size, 128 * kib, "but a slow one gives a smaller size")
    }

    // MARK: 2. The start

    func testAFileThatFollowsWithinAMinuteStartsWithTheLastSizeUpTo1MiB() {
        let memory = NXPieceMemory()
        let key = NXPieceMemory.key(peer: "pc-a", direction: "to_pc")
        let first = sizes(key: key, memory: memory, now: 100)
        XCTAssertEqual(first.cut(onWiFi: true).size, 128 * kib)
        for _ in 0..<8 { answer(first, 0.5) }
        first.finish(now: 200)
        XCTAssertEqual(sizes(key: key, memory: memory, now: 259).cut(onWiFi: true).size, 512 * kib)
        XCTAssertEqual(sizes(key: key, memory: memory, now: 261).cut(onWiFi: true).size, 128 * kib, "more than a minute later")

        let second = sizes(key: key, memory: memory, now: 210)
        for _ in 0..<12 { answer(second, 0.5) }
        XCTAssertEqual(second.cut(onWiFi: true).size, 4 * mib)
        second.finish(now: 300)
        XCTAssertEqual(sizes(key: key, memory: memory, now: 301).cut(onWiFi: true).size, mib, "1 MiB at most")
        XCTAssertEqual(sizes(top: 512 * kib, key: key, memory: memory, now: 301).cut(onWiFi: true).size, 512 * kib,
                       "and never more than the plan's size")
    }

    func testAnotherPCAndTheOtherDirectionHaveTheirOwnSize() {
        let memory = NXPieceMemory()
        let first = sizes(key: NXPieceMemory.key(peer: "pc-a", direction: "to_pc"), memory: memory)
        for _ in 0..<4 { answer(first, 0.5) }
        first.finish(now: 10)
        func start(_ peer: String?, _ direction: String) -> Int {
            sizes(key: NXPieceMemory.key(peer: peer, direction: direction), memory: memory, now: 11).cut(onWiFi: true).size
        }
        XCTAssertEqual(start("pc-a", "to_pc"), 256 * kib)
        XCTAssertEqual(start("pc-a", "to_iphone"), 128 * kib)
        XCTAssertEqual(start("pc-b", "to_pc"), 128 * kib)
        XCTAssertEqual(start(nil, "to_pc"), 128 * kib)
    }

    // MARK: 3. Fixed sizes

    func testOverTheCableEveryPieceKeepsThePlansSize() {
        let memory = NXPieceMemory()
        let key = NXPieceMemory.key(peer: "pc-a", direction: "to_pc")
        let cable = sizes(key: key, memory: memory)
        for _ in 0..<3 {
            let cut = cable.cut(onWiFi: false)
            XCTAssertEqual(cut, NXPieceSizes.Cut(size: 4 * mib, follows: false))
            cable.answered(cut, bytes: cut.size, seconds: 9, attempt: 1)
            cable.noAnswer(cut, attempt: 1)
        }
        cable.finish(now: 1)
        XCTAssertNil(memory.size(for: key, now: 2), "the cable says nothing about the Wi-Fi")
        // The cable comes out, and later it is back.
        XCTAssertEqual(cable.cut(onWiFi: true).size, 128 * kib)
        XCTAssertEqual(answer(cable, 0.5), 128 * kib)
        XCTAssertEqual(cable.cut(onWiFi: false).size, 4 * mib)
    }

    func testASizeFromAdvancedAndASpeedTestStayFixed() {
        func plan(_ source: String, trial: NXTuneProfile?) -> NXTunePlan {
            let job = NXTuneJob(peer: nil, route: .wifi, workload: .one, peerBuild: nil, trial: trial)
            return NXTunePlan(chunk: 2 * mib, workers: 4, budgeted: false, source: source, job: job, engine: .upload)
        }
        XCTAssertFalse(plan("default", trial: nil).hasFixedSize)
        XCTAssertTrue(plan("manual", trial: nil).hasFixedSize)
        XCTAssertTrue(plan("optimized", trial: nil).hasFixedSize)
        XCTAssertTrue(plan("default", trial: .standard).hasFixedSize, "a speed test, also with the usual size")
        let fixed = sizes(top: 2 * mib, fixed: true)
        for seconds in [0.1, 0.1, 0.1, 0.1, 9] { XCTAssertEqual(answer(fixed, seconds), 2 * mib) }
        fixed.noAnswer(fixed.cut(onWiFi: true), attempt: 1)
        XCTAssertEqual(fixed.cut(onWiFi: true).size, 2 * mib)
        XCTAssertFalse(fixed.isTooLarge(2 * mib, onWiFi: true))
    }

    // MARK: 4. The download queue

    func testThePiecesCoverTheFileOnceWithChangingSizesAndAPieceThatGoesBack() {
        let size = Int64(3 * mib + 5)
        let queue = NXPieceQueue(RangeLedger().missing(size: size))
        let written = RangeLedger()
        var total: Int64 = 0
        var steps = [128 * kib, mib, 256 * kib, 512 * kib].makeIterator()
        var wentBack = false
        while let piece = queue.next(steps.next() ?? 128 * kib) {
            if piece.end - piece.start == Int64(mib), !wentBack {
                wentBack = true
                queue.putBack(piece)
                let again = queue.next(128 * kib)
                XCTAssertEqual(again, USBByteRanges.Span(start: piece.start, end: piece.start + Int64(128 * kib)), "its place comes next")
                if let again { queue.putBack(again) }
                continue
            }
            total += piece.end - piece.start
            written.insert(piece.start, length: piece.end - piece.start)
        }
        XCTAssertTrue(wentBack)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(total, size, "no byte twice")
        XCTAssertEqual(written.bytes, size)
        XCTAssertEqual(written.missing(size: size), [])
    }

    func testAfterABreakOnlyTheMissingRangesCome() {
        let written = RangeLedger()
        written.insert(0, length: 100)
        written.insert(300, length: 50)
        written.insert(100, length: 100)
        let queue = NXPieceQueue(written.missing(size: 500))
        var pieces: [USBByteRanges.Span] = []
        while let piece = queue.next(80) { pieces.append(piece) }
        XCTAssertEqual(pieces, [USBByteRanges.Span(start: 200, end: 280), USBByteRanges.Span(start: 280, end: 300),
                                USBByteRanges.Span(start: 350, end: 430), USBByteRanges.Span(start: 430, end: 500)])
        XCTAssertNil(queue.next(80))
    }

    // MARK: 5. The speed

    func testTheSpeedStaysBetweenTwoPieces() throws {
        var rate = TransferRate()
        rate.reset(bytes: 0, now: 0)
        // 524,288 bytes more every 1.2 s, looked at every 0.3 s, for a minute.
        for look in 1...200 {
            let bytes = Int64(look / 4) * 524_288
            rate.observe(bytes: bytes, now: Double(look) * 0.3)
            XCTAssertFalse(rate.stalled, "look \(look)")
            guard look >= 4 else {
                XCTAssertNil(rate.bytesPerSecond, "nothing has come yet")
                continue
            }
            XCTAssertEqual(try XCTUnwrap(rate.bytesPerSecond), 436_907, accuracy: 1, "look \(look)")
        }
        let last = Int64(50) * 524_288
        rate.observe(bytes: last, now: 60 + 4.8)
        XCTAssertFalse(rate.stalled)
        XCTAssertNotNil(rate.bytesPerSecond)
        rate.observe(bytes: last, now: 60 + 5.1)
        XCTAssertTrue(rate.stalled)
        XCTAssertNil(rate.bytesPerSecond)
    }

    // MARK: 6. The words

    @MainActor func testTheBarNamesWhatACopyRunsThrough() {
        func words(_ way: TransferWay?) -> String {
            TransferPhase.of(bytes: 5, reconnecting: false, verifying: false, link: way).text
        }
        XCTAssertEqual(words(TransferWay(CompanionLink.wifi)), "Wi-Fi · Companion")
        XCTAssertEqual(words(TransferWay(CompanionLink.usb)), "USB · Companion")
        XCTAssertEqual(words(.smb), "SMB")
        XCTAssertEqual(words(.sftp), "SFTP")
        XCTAssertEqual(words(.webdav), "WebDAV")
        XCTAssertEqual(words(nil), "Transferring")

        var rate = TransferRate()
        rate.reset(bytes: 0, now: 0)
        rate.observe(bytes: 450_000, now: 1)
        let line = words(.wifi) + " · " + TransferCenter.speedLine(rate: &rate, bytes: 450_000, total: 90_450_000, now: 1)
        XCTAssertEqual(line, "Wi-Fi · Companion · 0.45 MB/s · 3 min 20 s remaining")
    }

    @MainActor func testTheDestinationCountsFirstThenTheSource() async throws {
        let companion = try QuietServer(companion: true), other = try QuietServer(companion: false)
        defer { companion.stop(); other.stop() }
        let pc = try await WebDAVSession.connect(url: "http://127.0.0.1:\(companion.start())", auth: .none)
        let web = try await WebDAVSession.connect(url: "http://127.0.0.1:\(other.start())", auth: .none)
        defer { pc.disconnect(); web.disconnect() }
        let share = Location.share(try Share(host: "nas", share: "work", user: "amin", password: "pw"), "/")
        func way(_ origin: Location, _ destination: Location) -> TransferWay? {
            TransferCenter.way(origin: origin, destination: destination)()
        }
        XCTAssertEqual(way(.appFiles, .webdav(pc, "/")), .usb, "127.0.0.1 is the cable")
        XCTAssertEqual(way(.webdav(pc, "/"), .appFiles), .usb)
        XCTAssertEqual(way(.appFiles, .webdav(web, "/")), .webdav)
        XCTAssertEqual(way(.webdav(pc, "/"), .webdav(web, "/")), .webdav)
        XCTAssertEqual(way(.webdav(web, "/"), .webdav(pc, "/")), .usb)
        XCTAssertEqual(way(.webdav(pc, "/"), share), .smb)
        XCTAssertEqual(way(share, .appFiles), .smb)
        XCTAssertNil(way(.appFiles, .appFiles))
    }

    func testPreparingEndsWhenTheFirstPieceLeaves() {
        let meter = TransferMeter()
        func phase() -> TransferPhase {
            TransferPhase.of(bytes: meter.bytes, sent: meter.byteTimes.first != nil, reconnecting: false, verifying: false, link: .wifi)
        }
        XCTAssertEqual(phase(), .preparing)
        meter.cancellationOnly().sending()
        XCTAssertEqual(meter.bytes, 0, "nothing is confirmed yet")
        XCTAssertEqual(phase(), .transferring(.wifi))
        meter.add(131_072)
        XCTAssertEqual(phase(), .transferring(.wifi))
    }
}

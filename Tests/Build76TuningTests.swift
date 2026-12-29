import XCTest
@testable import Newexplorer

/// Build 76 / Build 83 (section 6): retained memory-budget tests after Testing, manual tuning, and bench-v1 were removed.
final class Build76TuningTests: XCTestCase {
    private let mib = 1 << 20

    /// Build 83 (review repair 11c): default piece sizes and connection counts stay clamped to the Build 75 bounds.
    func testDefaultsAreTheBuild75Formulas() {
        let dl1 = WebDAVSession.defaultDownloadPlan(chunkSize: 8 * mib, maxStreams: 4)
        XCTAssertEqual(dl1.chunk, 4 * mib)
        XCTAssertEqual(dl1.workers, 4)

        let dl2 = WebDAVSession.defaultDownloadPlan(chunkSize: 512 * 1024, maxStreams: 1)
        XCTAssertEqual(dl2.chunk, mib)
        XCTAssertEqual(dl2.workers, 2)

        let dl3 = WebDAVSession.defaultDownloadPlan(chunkSize: 4 * mib, maxStreams: 16)
        XCTAssertEqual(dl3.chunk, 4 * mib)
        XCTAssertEqual(dl3.workers, 6)

        let ul1 = WebDAVSession.defaultUploadPlan(chunkSize: 256 * 1024, maxStreams: 1)
        XCTAssertEqual(ul1.chunk, 512 * 1024)
        XCTAssertEqual(ul1.workers, 1)

        let ul2 = WebDAVSession.defaultUploadPlan(chunkSize: 16 * mib, maxStreams: 4)
        XCTAssertEqual(ul2.chunk, 8 * mib)
        XCTAssertEqual(ul2.workers, 4)
    }

    func testReadingTheRestForTheHashAfterABreakIsHeldInTheBudget() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b7615-\(UUID().uuidString).bin")
        try Data(repeating: 7, count: 3 * mib + 5).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        _ = lseek(fd, off_t(mib), SEEK_SET)

        let plan = NXTransferPlan(chunk: mib, workers: 2)
        let before = NXByteBudget.shared.stats.used
        var hashed = 0
        let end = try await WebDAVSession.hashRest(fd: fd, from: Int64(mib), size: Int64(3 * mib + 5), chunk: mib, plan: plan,
                                                   check: {}, update: { hashed += $0.count })
        XCTAssertEqual(end, Int64(3 * mib + 5))
        XCTAssertEqual(hashed, 2 * mib + 5)
        XCTAssertEqual(plan.memoryPeak, mib, "each piece was held while it was read, one at a time")
        XCTAssertEqual(NXByteBudget.shared.stats.used, before, "and given back")
    }

    func testByteBudgetAcquireReleaseAndStartupCleanupRemovesOldTuningAndBenchDir() async throws {
        let budget = NXByteBudget(cap: 4 * mib)
        let waited1 = try await budget.acquire(2 * mib)
        XCTAssertFalse(waited1)
        XCTAssertEqual(budget.stats.used, 2 * mib)
        budget.release(2 * mib)
        XCTAssertEqual(budget.stats.used, 0)

        // Section 6, rules 1 & 2: one-time startup cleanup removes old tuning defaults and Library/Caches/NXBench.
        let suite = "nx.b83.s6.cleanup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"advanced":true}"#.utf8), forKey: "nx.transferTuning.v1")
        defaults.set(Data("[]".utf8), forKey: "nx.benchHistory.v1")

        let caches = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b83-s6-caches-\(UUID().uuidString)")
        let oldBench = caches.appendingPathComponent("NXBench/0123456789abcdef0123456789abcdef", isDirectory: true)
        try FileManager.default.createDirectory(at: oldBench, withIntermediateDirectories: true)
        try Data("leftover".utf8).write(to: oldBench.appendingPathComponent("f0000.bin"))
        defer { try? FileManager.default.removeItem(at: caches) }

        CopyCleanup.sweepOldBenchAndTuning(defaults: defaults, cachesDirectory: caches)
        XCTAssertNil(defaults.object(forKey: "nx.transferTuning.v1"))
        XCTAssertNil(defaults.object(forKey: "nx.benchHistory.v1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: caches.appendingPathComponent("NXBench").path))
    }
}

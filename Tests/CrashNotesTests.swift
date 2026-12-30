import XCTest
@testable import Newexplorer

/// Build 85, error on purpose 19: a crash in the form in which iOS reports it. The numbers and names are made up.
final class CrashNotesTests: XCTestCase {
    static func report(signal: Int = 5, build: String = "80", day: String = "2026-12-24") -> Data {
        Data("""
        {"timeStampBegin":"\(day) 21:00:00 +0000","timeStampEnd":"\(day) 21:00:00 +0000",
         "crashDiagnostics":[{"version":"1.0.0",
          "diagnosticMetaData":{"appBuildVersion":"\(build)","appVersion":"2.0.\(build)","osVersion":"iPhone OS 27.2 (24C101)","deviceType":"iPhone18,2",
            "signal":\(signal),"exceptionType":6,"exceptionCode":1,"terminationReason":"Namespace SIGNAL, Code 5 Trace\\/BPT trap: 5 Holiday.jpg"},
          "callStackTree":{"callStackPerThread":true,"callStacks":[
            {"threadAttributed":false,"callStackRootFrames":[{"binaryName":"libsystem_kernel.dylib","offsetIntoBinaryTextSegment":99,"sampleCount":1}]},
            {"threadAttributed":true,"callStackRootFrames":[{"binaryName":"libswiftCore.dylib","offsetIntoBinaryTextSegment":77,"sampleCount":1,"address":123,
              "subFrames":[{"binaryName":"Newexplorer","offsetIntoBinaryTextSegment":123456,"sampleCount":1,
                "subFrames":[{"binaryName":"my photos\\/Holiday","offsetIntoBinaryTextSegment":5,"sampleCount":1}]}]}]}]}}],
         "hangDiagnostics":[{"diagnosticMetaData":{"hangDuration":"3.2 sec","appBuildVersion":"\(build)"},
          "callStackTree":{"callStacks":[{"callStackRootFrames":[
            {"binaryName":"UIKitCore","offsetIntoBinaryTextSegment":1,"sampleCount":2},
            {"binaryName":"Newexplorer","offsetIntoBinaryTextSegment":2,"sampleCount":40}]}]}}],
         "cpuExceptionDiagnostics":[{"diagnosticMetaData":{"totalCPUTime":"80 sec"}}],
         "diskWriteExceptionDiagnostics":[{"diagnosticMetaData":{"writesCaused":"2000 byte"}}]}
        """.utf8)
    }

    func testACrashIsItsNumbersItsDayAndItsPlaces() throws {
        let rows = NXCrashNotes.rows(Self.report())
        XCTAssertEqual(rows.map { $0["kind"] as? String }, ["crash", "freeze", "processor", "disk"])
        let crash = rows[0]
        XCTAssertEqual(crash["signal"] as? Int64, 5)
        XCTAssertEqual(crash["exception"] as? Int64, 6)
        XCTAssertEqual(crash["exception_code"] as? Int64, 1)
        XCTAssertEqual(crash["reason_code"] as? Int64, 5)
        XCTAssertEqual(crash["app_build"] as? Int, 80)
        XCTAssertEqual(crash["day"] as? Int, 20_261_224)
        XCTAssertEqual(crash["frames"] as? [String], ["libswiftCore.dylib+77", "Newexplorer+123456", "my_photos_Holiday+5"])
        XCTAssertEqual(rows[1]["duration_ms"] as? Int64, 3200)
        XCTAssertEqual(rows[1]["frames"] as? [String], ["Newexplorer+2"], "the way that took the time")
        XCTAssertEqual(rows[2]["duration_ms"] as? Int64, 80_000)
        XCTAssertFalse("\(rows)".contains("Holiday.jpg"))
    }

    func testAnUnknownFormIsNoCrashOfTheReport() {
        XCTAssertTrue(NXCrashNotes.rows(Data("not json".utf8)).isEmpty)
        XCTAssertTrue(NXCrashNotes.rows(Data("[1]".utf8)).isEmpty)
        XCTAssertEqual(NXCrashNotes.rows(Data(#"{"crashDiagnostics":[{}]}"#.utf8)).map { $0["kind"] as? String }, ["crash"])
        XCTAssertEqual(NXCrashNotes.endCode("Namespace SPRINGBOARD, Code 0x8badf00d"), 0x8bad_f00d)
        XCTAssertNil(NXCrashNotes.endCode("Holiday"))
        XCTAssertNil(NXCrashNotes.day("Holiday 2026"))
        XCTAssertNil(NXCrashNotes.milliseconds("very long"))
    }

    func testAtMostTwelvePlaces() {
        var frame: [String: Any] = ["binaryName": "Newexplorer", "offsetIntoBinaryTextSegment": 30]
        for n in (0..<30).reversed() { frame = ["binaryName": "Newexplorer", "offsetIntoBinaryTextSegment": n, "subFrames": [frame]] }
        let frames = NXCrashNotes.frames(["callStacks": [["callStackRootFrames": [frame]]]])
        XCTAssertEqual(frames.count, 12)
        XCTAssertEqual(frames.first, "Newexplorer+0")
    }

    #if canImport(MetricKit)
    /// The ten old files of an iPhone get their lines once, and each new one once.
    func testEachReportOfIOSIsToldOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("crash-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let metrics = folder.appendingPathComponent("MetricKit", isDirectory: true)
        try FileManager.default.createDirectory(at: metrics, withIntermediateDirectories: true)
        for n in 0..<3 { try Self.report(signal: n).write(to: metrics.appendingPathComponent("diagnostic-\(n)-old.json")) }
        let log = NXDiagnostics(directory: folder.appendingPathComponent("log"))
        let collector = NXMetricCollector(directory: metrics, log: log)
        collector.tellNew()
        collector.tellNew()
        NXMetricCollector(directory: metrics, log: log).tellNew()
        collector.save([Self.report(signal: 9)])
        collector.tellNew()
        let rows = try await log.records().split(separator: 10).compactMap { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        let crashes = rows.filter { $0["stage"] as? String == "crash" && $0["kind"] as? String == "crash" }
        XCTAssertEqual(crashes.compactMap { $0["signal"] as? Int }, [0, 1, 2, 9])
        XCTAssertEqual(collector.saved().count, 4, "the list of what was told is no report")
    }
    #endif
}

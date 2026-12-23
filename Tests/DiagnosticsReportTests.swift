import Foundation
import XCTest
@testable import Newexplorer

/// Build 74: the shared diagnostics report (one ZIP).
final class DiagnosticsReportTests: XCTestCase {
    private func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private let device = NXDeviceFacts(model: "iPhone18,2", system: "iOS 26.0", appVersion: "2.0.74", appBuild: "74",
                                       freeBytes: 1_000, totalBytes: 2_000, memoryBytes: 8_000, batteryPercent: 80,
                                       batteryState: "charging", thermalState: "nominal", lowPowerMode: false,
                                       systemUptimeSeconds: 60,
                                       network: NXNetworkFacts(status: "online", interfaces: ["wifi"], expensive: false, constrained: false))

    private func summary(_ entries: [NXDiagnosticsReport.Entry]) throws -> [String: Any] {
        let first = try XCTUnwrap(entries.first)
        XCTAssertEqual(first.name, NXDiagnosticsReport.summaryName)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: first.data) as? [String: Any])
    }

    func testCrashReportLosesFreeTextButKeepsStacks() throws {
        let payload: [String: Any] = [
            "crashDiagnostics": [[
                "diagnosticMetaData": ["exceptionType": 1, "signal": 11,
                                       "exceptionReason": ["composedMessage": "private/photo.jpg missing"],
                                       "virtualMemoryRegionInfo": "0x1 /private/var/mobile/file"],
                "callStackTree": ["callStacks": [["threadAttributed": true]]]
            ]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let clean = try XCTUnwrap(NXMetricCollector.clean(data))
        let text = try XCTUnwrap(String(data: clean, encoding: .utf8))
        XCTAssertFalse(text.contains("private"))
        XCTAssertFalse(text.contains("exceptionReason"))
        XCTAssertTrue(text.contains("callStackTree"))
        XCTAssertTrue(text.contains("\"signal\":11"))
        XCTAssertNil(NXMetricCollector.clean(Data("not json".utf8)))
    }

    func testCollectorKeepsOnlyTheNewestReports() throws {
        let dir = temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let collector = NXMetricCollector(directory: dir)
        for i in 0..<(NXMetricCollector.keep + 3) {
            collector.save([Data("{\"n\":\(i)}".utf8)])
            Thread.sleep(forTimeInterval: 0.002)
        }
        let saved = collector.saved()
        XCTAssertEqual(saved.count, NXMetricCollector.keep)
        let last = try String(contentsOf: try XCTUnwrap(saved.last), encoding: .utf8)
        XCTAssertEqual(last, "{\"n\":\(NXMetricCollector.keep + 2)}")
    }

    func testConnectionFactsUseFixedNamesAndCleanVersions() {
        let facts = NXConnectionFacts(routes: [.usb, .companionWiFi, .smb, .sftp], usbCable: true, wifiLink: false,
                                      pcBrowsing: true, companionVersions: ["2.0.74", "2.0.74", "1.0<script>", nil])
        XCTAssertEqual(facts.routes, ["usb", "companion_wifi", "smb", "sftp"])
        XCTAssertEqual(facts.companionVersions, ["1.0", "2.0.74"])
        XCTAssertNil(NXConnectionFacts.version("abc"))
    }

    func testReportWithPCRecordsAndCrashes() throws {
        let iphone = Data("{\"schema\":72,\"stage\":\"launch\"}\n{\"schema\":72,\"stage\":\"export_requested\"}\n".utf8)
        let pc = Data("{\"schema\":72,\"component\":\"engine\",\"utc_ms\":1,\"seq\":0,\"stage\":\"start\"}\nC:/private/photo.jpg\n{\"schema\":71}\n".utf8)
        let crash = Data("{\"hangDiagnostics\":[{\"hangDuration\":\"3 sec\"}]}".utf8)
        let connections = NXConnectionFacts(routes: [.usb], usbCable: true, wifiLink: false, pcBrowsing: false,
                                            companionVersions: ["2.0.74"])
        let entries = try NXDiagnosticsReport.entries(device: device, connections: connections, iphoneEvents: iphone,
                                                      pcEvents: pc, pcStatus: .notConnected, crashReports: [crash, crash])
        XCTAssertEqual(entries.map(\.name), ["report.json", "iphone-events.jsonl", "pc-companion.jsonl",
                                             "crash-reports/diagnostic-1.json"])
        let pcText = try XCTUnwrap(String(data: entries[2].data, encoding: .utf8))
        XCTAssertFalse(pcText.contains("private"))
        XCTAssertFalse(pcText.contains("\"schema\":71"))
        let report = try summary(entries)
        XCTAssertEqual(report["schema"] as? Int, 74)
        XCTAssertEqual(report["pc_diagnostics"] as? String, "included")
        XCTAssertEqual(report["iphone_event_lines"] as? Int, 2)
        XCTAssertEqual(report["pc_event_lines"] as? Int, 1)
        XCTAssertEqual(report["crash_reports"] as? Int, 1)
        let deviceFacts = try XCTUnwrap(report["device"] as? [String: Any])
        XCTAssertEqual(deviceFacts["model"] as? String, "iPhone18,2")
        XCTAssertEqual(deviceFacts["battery_percent"] as? Int, 80)
        let routes = try XCTUnwrap(report["connections"] as? [String: Any])
        XCTAssertEqual(routes["routes"] as? [String], ["usb"])
    }

    func testReportWithoutPCSaysWhy() throws {
        let none = NXConnectionFacts(routes: [], usbCable: false, wifiLink: false, pcBrowsing: false, companionVersions: [])
        let entries = try NXDiagnosticsReport.entries(device: device, connections: none, iphoneEvents: Data(),
                                                      pcEvents: nil, pcStatus: .notSupported, crashReports: [])
        XCTAssertEqual(entries.map(\.name), ["report.json", "iphone-events.jsonl"])
        XCTAssertEqual(try summary(entries)["pc_diagnostics"] as? String, "not_supported")
    }

    func testReportIsOneZipWithEveryFile() async throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let events = NXDiagnostics(directory: root.appendingPathComponent("events"), limit: 4_000)
        events.event("launch", id: "private/path.jpg")
        let metrics = NXMetricCollector(directory: root.appendingPathComponent("metrics"))
        metrics.save([Data("{\"cpuExceptionDiagnostics\":[]}".utf8)])
        let none = NXConnectionFacts(routes: [], usbCable: false, wifiLink: false, pcBrowsing: false, companionVersions: [])
        let url = try await NXDiagnosticsReport.make(device: device, connections: none, companion: nil,
                                                     events: events, metrics: metrics,
                                                     folder: root.appendingPathComponent("out"))
        XCTAssertTrue(url.lastPathComponent.hasPrefix("NewExplorer-Diagnostics-2.0.74-"))
        XCTAssertEqual(url.pathExtension, "zip")
        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(4)), [0x50, 0x4B, 0x03, 0x04])
        for name in ["report.json", "iphone-events.jsonl", "crash-reports/diagnostic-1.json"] {
            XCTAssertNotNil(data.range(of: Data(name.utf8)), name)
        }
        XCTAssertNil(data.range(of: Data("pc-companion.jsonl".utf8)))
    }

    func testFileNameUsesTheVersionAndTime() {
        var parts = DateComponents()
        parts.year = 2026; parts.month = 12; parts.day = 17; parts.hour = 14; parts.minute = 5
        let date = Calendar.current.date(from: parts)!
        XCTAssertEqual(NXDiagnosticsReport.fileName(version: "2.0.74", now: date), "NewExplorer-Diagnostics-2.0.74-20261217-1405.zip")
        XCTAssertEqual(NXDiagnosticsReport.fileName(version: "development", now: date), "NewExplorer-Diagnostics-dev-20261217-1405.zip")
    }

    // Build 74 review: a PC line that passes the schema check still brings only known fields.
    func testPCRecordsKeepOnlyKnownFieldsOfTheRightType() throws {
        let line = """
        {"schema":72,"component":"engine","build":"2.0.74","utc_ms":5,"seq":1,"stage":"phone_reply",        "operation":"abcdef1234567890abcdef1234567890","path":"C:/Users/amine/photo.jpg","note":"secret",        "data":{"item":1,"status":201,"name":"photo.jpg","where":"C:/x","list":[1],"outcome":"arrived",        "kind":"NotFound","item_name":"photo","detail":"start v2.0.74"}}
        {"schema":72,"component":"window","utc_ms":5,"seq":2,"stage":"watchdog","operation":"../x","pid":"9",        "detail":"bound to 192.168.1.20:8443"}
        {"schema":72,"component":"iphone","utc_ms":5,"seq":3,"stage":"x"}
        {"schema":72,"component":"engine","utc_ms":"5","seq":4,"stage":"x"}
        """
        let clean = NXDiagnosticsReport.cleanPCRecords(Data(line.utf8))
        let rows = try clean.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows[0].keys), ["schema", "component", "build", "utc_ms", "seq", "stage", "operation", "data"])
        let data = try XCTUnwrap(rows[0]["data"] as? [String: Any])
        XCTAssertEqual(Set(data.keys), ["item", "status", "outcome", "kind", "detail"])
        XCTAssertEqual(Set(rows[1].keys), ["schema", "component", "utc_ms", "seq", "stage"])
        let text = try XCTUnwrap(String(data: clean, encoding: .utf8))
        for leak in ["photo", "secret", "C:", "192.168", "../"] { XCTAssertFalse(text.contains(leak), leak) }
    }

    // Build 74 review: recording an event never holds up the caller, even when many arrive at once.
    /// Build 79 (NX079-03): the report shared from the iPhone keeps what the PC's records say about the engine, the
    /// route, why something was refused and what a control did. Names, paths and free text still don't get through.
    func testPCRecordsKeepTheirFixedWordsAndNothingElse() throws {
        let fields: [String: Any] = ["engine": "pc_upload_v2", "workload": "screen_one", "route_seq": "wifi_usb", "profile": "default",
                                     "initiator": "pc", "reason": "check", "state": "paused", "control": "cancel", "preferred": "usb",
                                     "phase": "verifying", "run": String(repeating: "a", count: 32), "chunk_sizes": [1, 2, 4], "pauses": 2]
        var row: [String: Any] = ["schema": 72, "utc_ms": 5, "seq": 1, "component": "engine", "stage": "save_pause", "data": fields]
        func clean() throws -> [String: Any] {
            let data = NXDiagnosticsReport.cleanPCRecords(try JSONSerialization.data(withJSONObject: row))
            return try XCTUnwrap(XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])["data"] as? [String: Any])
        }
        let kept = try clean()
        XCTAssertEqual(Set(kept.keys), Set(fields.keys))
        XCTAssertEqual(kept["route_seq"] as? String, "wifi_usb")
        row["data"] = ["name": "film.mov", "file": "secret", "reason": "C:/Users/me/film.mov", "engine": "192.168.1.4", "state": "it broke",
                       "chunk_sizes": ["film.mov"], "control": String(repeating: "x", count: 33)]
        XCTAssertTrue(try clean().isEmpty)
    }

    func testRecordingEventsStaysCheapForTheCaller() async throws {
        let folder = temp()
        let events = NXDiagnostics(directory: folder, limit: 64 * 1024)
        let started = Date()
        for i in 0..<5_000 { events.event("overhead", item: i) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        let saved = try await events.records()
        XCTAssertGreaterThan(NXDiagnosticsReport.lineCount(saved), 0)
        let size = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        XCTAssertLessThanOrEqual(size, 2 * 64 * 1024)
        try? FileManager.default.removeItem(at: folder)
    }
}

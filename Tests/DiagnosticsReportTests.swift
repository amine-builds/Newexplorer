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
        let pc = Data("{\"schema\":72,\"component\":\"engine\",\"stage\":\"start\"}\nC:/private/photo.jpg\n{\"schema\":71}\n".utf8)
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
}

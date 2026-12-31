import Foundation
import MetricKit
import Network
import UIKit
import ZIPFoundation

/// Build 74: one diagnostics report the user shares from the gear menu. It is a single ZIP with
/// the iPhone's event records, facts about the device, the crash and freeze reports that iOS gives
/// the app, the connections open right now, and the PC's own records when Companion is connected.
/// The user sees the share sheet and decides where it goes; nothing is sent by itself.
/// Like the event records, it holds no file names, paths, addresses, passwords or free-form error text.

// MARK: - Crash and freeze reports (MetricKit)

/// Keeps the diagnostic payloads iOS delivers (crashes, hangs, CPU and disk-write warnings) under
/// Diagnostics/MetricKit, newest `keep` only. Free-form text fields are removed before saving.
final class NXMetricCollector: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = NXMetricCollector()
    static let keep = 10
    /// Fields that can carry text written by code or the system at run time (exception messages,
    /// memory region names). Call stacks, codes and signals stay.
    static let removedKeys: Set<String> = ["exceptionReason", "composedMessage", "formatString", "arguments",
                                           "virtualMemoryRegionInfo"]

    let directory: URL
    private let lock = NSLock()
    private var started = false

    private let log: NXDiagnostics

    init(directory: URL? = nil, log: NXDiagnostics = .shared) {
        self.log = log
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true)
            .appendingPathComponent("MetricKit", isDirectory: true)
        super.init()
    }

    func start() {
        let first: Bool = lock.withLock {
            defer { started = true }
            return !started
        }
        guard first else { return }
        MXMetricManager.shared.add(self)
        // Build 85: what earlier versions saved gets its lines once, too.
        DispatchQueue.global(qos: .utility).async { self.tellNew() }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        save(payloads.map { $0.jsonRepresentation() })
        log.event("crash_reports_received", item: payloads.count)
    }

    func save(_ items: [Data]) {
        lock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for data in items {
                guard let clean = Self.clean(data) else { continue }
                let stamp = Int64(Date().timeIntervalSince1970 * 1000)
                let name = "diagnostic-\(stamp)-\(UUID().uuidString.prefix(8).lowercased()).json"
                try? clean.write(to: directory.appendingPathComponent(name), options: .atomic)
            }
            let all = savedLocked()
            if all.count > Self.keep {
                for old in all.prefix(all.count - Self.keep) { try? fm.removeItem(at: old) }
            }
        }
        tellNew()
    }

    /// Build 85: one line for each crash in the saved reports that has none yet (`NXCrashNotes`).
    func tellNew() {
        let rows: [[String: Any]] = lock.withLock {
            let told = Set((try? JSONDecoder().decode([String].self, from: Data(contentsOf: toldURL))) ?? [])
            let all = savedLocked()
            let new = all.filter { !told.contains($0.lastPathComponent) }
            guard !new.isEmpty else { return [] }
            // Before the lines are written: rather one that is missing than the same ones at each start.
            guard let list = try? JSONEncoder().encode(all.map(\.lastPathComponent)), (try? list.write(to: toldURL, options: .atomic)) != nil else { return [] }
            return new.flatMap { (try? Data(contentsOf: $0)).map(NXCrashNotes.rows) ?? [] }
        }
        for row in rows { log.problem("crash", fields: row, id: "") }
    }
    private var toldURL: URL { directory.appendingPathComponent("told.json") }

    /// Saved reports, oldest first.
    func saved() -> [URL] { lock.withLock { savedLocked() } }

    private func savedLocked() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("diagnostic-") && $0.hasSuffix(".json") }
            .sorted()
            .map { directory.appendingPathComponent($0) }
    }

    /// The payload as JSON without the removed fields, or nil when it isn't JSON.
    static func clean(_ data: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return try? JSONSerialization.data(withJSONObject: strip(object), options: [.sortedKeys])
    }

    static func strip(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, inner) in dict where !removedKeys.contains(key) { out[key] = strip(inner) }
            return out
        }
        if let array = value as? [Any] { return array.map { strip($0) } }
        return value
    }
}

// MARK: - Facts in the report

struct NXNetworkFacts: Codable, Sendable, Equatable {
    var status: String
    var interfaces: [String]
    var expensive: Bool
    var constrained: Bool

    static let unknown = NXNetworkFacts(status: "unknown", interfaces: [], expensive: false, constrained: false)
}

struct NXDeviceFacts: Codable, Sendable, Equatable {
    var model: String
    var system: String
    var appVersion: String
    var appBuild: String
    var freeBytes: Int64
    var totalBytes: Int64
    var memoryBytes: UInt64
    /// 0 to 100, or -1 when iOS doesn't say.
    var batteryPercent: Int
    var batteryState: String
    var thermalState: String
    var lowPowerMode: Bool
    var systemUptimeSeconds: Int
    var network: NXNetworkFacts

    @MainActor
    static func collect() async -> NXDeviceFacts {
        let device = UIDevice.current
        let wasMonitoring = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let state = device.batteryState
        device.isBatteryMonitoringEnabled = wasMonitoring
        let info = ProcessInfo.processInfo
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let space = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        let network = await networkFacts()
        return NXDeviceFacts(
            model: modelIdentifier(),
            system: "iOS " + device.systemVersion,
            appVersion: CompanionBundle.appName,
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            freeBytes: space?.volumeAvailableCapacityForImportantUsage ?? -1,
            totalBytes: Int64(space?.volumeTotalCapacity ?? -1),
            memoryBytes: info.physicalMemory,
            batteryPercent: level < 0 ? -1 : Int((level * 100).rounded()),
            batteryState: batteryName(state),
            thermalState: thermalName(info.thermalState),
            lowPowerMode: info.isLowPowerModeEnabled,
            systemUptimeSeconds: Int(info.systemUptime),
            network: network)
    }

    /// The hardware model, such as "iPhone18,2". Never the name the user gave the iPhone.
    static func modelIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var system = utsname()
        uname(&system)
        let bytes = withUnsafeBytes(of: &system.machine) { Array($0) }
        let text = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        return text.isEmpty ? "unknown" : text
    }

    static func batteryName(_ state: UIDevice.BatteryState) -> String {
        switch state {
        case .unplugged: return "unplugged"
        case .charging: return "charging"
        case .full: return "full"
        default: return "unknown"
        }
    }

    static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Whether the iPhone is online and over which kinds of link. No network names or addresses.
    static func networkFacts(timeout: TimeInterval = 2) async -> NXNetworkFacts {
        await withCheckedContinuation { (continuation: CheckedContinuation<NXNetworkFacts, Never>) in
            let monitor = NWPathMonitor()
            let once = NXOnce()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: NXDeviceFacts.describe(path))
            }
            monitor.start(queue: DispatchQueue(label: "NewExplorer.DiagnosticsNetwork"))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(returning: .unknown)
            }
        }
    }

    static func describe(_ path: NWPath) -> NXNetworkFacts {
        let status: String
        switch path.status {
        case .satisfied: status = "online"
        case .unsatisfied: status = "offline"
        case .requiresConnection: status = "requires_connection"
        @unknown default: status = "unknown"
        }
        var kinds: [String] = []
        if path.usesInterfaceType(.wifi) { kinds.append("wifi") }
        if path.usesInterfaceType(.cellular) { kinds.append("cellular") }
        if path.usesInterfaceType(.wiredEthernet) { kinds.append("wired") }
        if path.usesInterfaceType(.loopback) { kinds.append("loopback") }
        if path.usesInterfaceType(.other) { kinds.append("other") }
        return NXNetworkFacts(status: status, interfaces: kinds, expensive: path.isExpensive, constrained: path.isConstrained)
    }
}

extension PhoneDetails {
    /// Build 85: the same facts as in the report, for the PC's page of this iPhone.
    init(_ facts: NXDeviceFacts, shares: [String], folders: Int) {
        self.init(model: facts.model, os: facts.system.replacingOccurrences(of: "iOS ", with: ""), app: facts.appVersion,
                  free: facts.freeBytes, total: facts.totalBytes, memory: facts.memoryBytes,
                  battery: facts.batteryPercent < 0 ? nil : facts.batteryPercent, charging: facts.batteryState == "charging",
                  hot: ["serious", "critical"].contains(facts.thermalState), shares: shares, folders: folders)
    }
}

/// Lets only the first of two callbacks through.
final class NXOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

struct NXConnectionFacts: Codable, Sendable, Equatable {
    var routes: [String]
    var usbCable: Bool
    var wifiLink: Bool
    var pcBrowsing: Bool
    var companionVersions: [String]
    /// Build 86: how Away stands on this iPhone, in one word. Never an address.
    var away: String? = nil

    static func name(_ route: ConnectionRoute) -> String {
        switch route {
        case .usb: return "usb"
        case .companionWiFi: return "companion_wifi"
        case .away: return "away"
        case .smb: return "smb"
        case .sftp: return "sftp"
        }
    }

    /// Keep exact build names or the numeric fields of a legacy version.
    static func version(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if let name = CompanionBundle.checkedName(raw) { return name }
        let kept = String(raw.filter { $0.isASCII && ($0.isNumber || $0 == ".") }.prefix(20))
        return kept.isEmpty ? nil : kept
    }

    init(routes: [ConnectionRoute], usbCable: Bool, wifiLink: Bool, pcBrowsing: Bool, companionVersions: [String?], away: String? = nil) {
        self.away = away
        self.routes = routes.map(Self.name)
        self.usbCable = usbCable
        self.wifiLink = wifiLink
        self.pcBrowsing = pcBrowsing
        self.companionVersions = Array(Set(companionVersions.compactMap(Self.version))).sorted()
    }
}

/// What happened to the PC's part of the report.
enum NXPCDiagnostics: String, Codable, Sendable {
    case included, notConnected = "not_connected", notSupported = "not_supported", unavailable
}

struct NXReportSummary: Codable, Sendable {
    var schema = 74
    var createdUtcMs: Int64
    var device: NXDeviceFacts
    var connections: NXConnectionFacts
    var pcDiagnostics: NXPCDiagnostics
    var iphoneEventLines: Int
    var pcEventLines: Int
    var crashReports: Int
    var files: [String]
}

// MARK: - The report

enum NXDiagnosticsReport {
    struct Entry: Equatable {
        let name: String
        let data: Data
    }

    static let summaryName = "report.json"
    static let iphoneName = "iphone-events.jsonl"
    static let pcName = "pc-companion.jsonl"

    static func lineCount(_ data: Data) -> Int { data.split(separator: 10).count }

    /// Only PC lines that are JSON objects with schema 72 are kept, the same rule the PC uses.
    /// Build 74 review: each kept line is rebuilt from the fields the PC is known to write, each checked
    /// for its type, so a line that passes the schema check can't bring anything else into the report.
    static func cleanPCRecords(_ data: Data) -> Data {
        var out = Data()
        for line in data.split(separator: 10) where line.count <= NXDiagnostics.maxIncidentBytes {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let clean = cleanPCRecord(object),
                  ((clean["stage"] as? String) == "incident" || line.count <= 2048),
                  let encoded = try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys]) else { continue }
            out.append(encoded)
            out.append(10)
        }
        return out
    }

    static func wholeNumber(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.doubleValue >= 0 && number.doubleValue == number.doubleValue.rounded(.towardZero)
    }

    static func isToken(_ text: String, max: Int) -> Bool {
        text.utf8.count <= max && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 46 || $0 == 45
        }
    }

    /// Short text the PC writes from constants and counters. Anything that could be a path, an
    /// address or an account is refused.
    static func isSafeText(_ text: String) -> Bool {
        guard text.utf8.count <= 220, text.utf8.allSatisfy({ (32..<127).contains($0) }),
              !text.contains(where: { "/\\@\"".contains($0) }) else { return false }
        let words = text.split(whereSeparator: { !($0.isASCII && ($0.isNumber || $0 == ".")) })
        return !words.contains { $0.split(separator: ".").count >= 4 }
    }

    /// The fields of a PC record that may hold text: fixed words the PC writes, or random hex. The same list as
    /// `WORD_FIELDS` in the Companion's nxlog.rs; a Companion test compares the two. Before Build 79 this list
    /// was shorter, so a report shared from the iPhone lost the engine, workload and route history of the PC's
    /// records (NX079-03).
    static let wordFields: Set<String> = ["kind", "outcome", "transport", "from", "to", "engine", "initiator", "route_seq",
                                          "workload", "profile", "run", "trial", "phase", "reason", "state", "control",
                                          "preferred",
                                          // Build 85: what was being done, on what kind of place, what kind of error,
                                          // and the files of the code.
                                          "doing", "place", "error", "src_file", "msg_file", "thread"]

    static func cleanPCRecord(_ object: [String: Any]) -> [String: Any]? {
        guard (object["schema"] as? Int) == 72, wholeNumber(object["utc_ms"]), wholeNumber(object["seq"]),
              let component = object["component"] as? String, component == "engine" || component == "window" else { return nil }
        var out: [String: Any] = [:]
        for (key, value) in object {
            switch key {
            case "schema", "utc_ms", "uptime_ms", "pid", "seq", "dropped":
                if wholeNumber(value) { out[key] = value }
            case "component":
                out[key] = component
            case "build":
                if let build = value as? String, NXConnectionFacts.version(build) == build { out[key] = build }
            case "operation":
                if let id = value as? String, id.isEmpty || NXDiagnostics.validID(id) { out[key] = id }
            case "stage":
                if let stage = value as? String, !stage.isEmpty, isToken(stage, max: 48) { out[key] = stage }
            case "detail":
                if let text = value as? String, isSafeText(text) { out[key] = text }
            case "data":
                guard let fields = value as? [String: Any] else { continue }
                var kept: [String: Any] = [:]
                for (name, field) in fields where isToken(name, max: 32) {
                    if field is NSNull { kept[name] = field; continue }
                    if let number = field as? NSNumber { kept[name] = number; continue }
                    // Build 79 (NX079-03): the piece sizes of an adaptive copy, a short list of numbers.
                    if name == "chunk_sizes", let sizes = field as? [Any], sizes.count <= 16, sizes.allSatisfy({ wholeNumber($0) }) {
                        kept[name] = sizes
                        continue
                    }
                    // Build 83 (section 5, rule 6): incident ring-buffer snapshots (up to 64 numeric rows).
                    if name == "samples", let rows = field as? [Any], rows.count <= 64,
                       rows.allSatisfy({ ($0 as? [Any]).map { $0.count <= 10 && $0.allSatisfy { $0 is NSNumber } } ?? false }) {
                        kept[name] = rows
                        continue
                    }
                    guard let text = field as? String else { continue }
                    if name == "detail" ? isSafeText(text)
                        : (wordFields.contains(name) && text.utf8.count <= 32
                           && isToken(text, max: 32) && !text.contains(".") && !text.contains("-")) {
                        kept[name] = text
                    }
                }
                out[key] = kept
            default:
                continue
            }
        }
        return out
    }

    /// The files in the ZIP, with report.json first so it is the first thing seen.
    static func entries(device: NXDeviceFacts, connections: NXConnectionFacts, iphoneEvents: Data,
                        pcEvents: Data?, pcStatus: NXPCDiagnostics, crashReports: [Data],
                        now: Date = Date()) throws -> [Entry] {
        var files: [Entry] = [Entry(name: iphoneName, data: iphoneEvents)]
        var pcLines = 0
        var status = pcStatus
        if let pcEvents {
            let clean = cleanPCRecords(pcEvents)
            pcLines = lineCount(clean)
            files.append(Entry(name: pcName, data: clean))
            status = .included
        }
        var seen = Set<Data>()
        var crashes = 0
        for report in crashReports {
            guard let clean = NXMetricCollector.clean(report), seen.insert(clean).inserted else { continue }
            crashes += 1
            files.append(Entry(name: "crash-reports/diagnostic-\(crashes).json", data: clean))
        }
        let summary = NXReportSummary(createdUtcMs: Int64(now.timeIntervalSince1970 * 1000), device: device,
                                      connections: connections, pcDiagnostics: status,
                                      iphoneEventLines: lineCount(iphoneEvents), pcEventLines: pcLines,
                                      crashReports: crashes, files: [summaryName] + files.map(\.name))
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return [Entry(name: summaryName, data: try encoder.encode(summary))] + files
    }

    static func fileName(version: String, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let safeVersion = NXConnectionFacts.version(version) ?? "dev"
        return "NewExplorer-Diagnostics-\(safeVersion)-\(formatter.string(from: now)).zip"
    }

    /// Writes the entries into one ZIP in `folder` (emptied first) and returns its URL.
    static func write(_ entries: [Entry], named name: String, in folder: URL) throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        let archive = try Archive(url: url, accessMode: .create)
        for entry in entries {
            let data = entry.data
            try archive.addEntry(with: entry.name, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: .deflate) { position, size in
                let start = Int(position)
                return data.subdata(in: start..<min(start + size, data.count))
            }
        }
        return url
    }

    /// Builds the whole report. `companion` is the PC session to ask for its records, if any.
    static func make(device: NXDeviceFacts, connections: NXConnectionFacts, companion: WebDAVSession?,
                     events: NXDiagnostics = .shared, metrics: NXMetricCollector = .shared,
                     folder: URL? = nil) async throws -> URL {
        let iphone = try await events.records()
        var pcEvents: Data?
        var pcStatus = NXPCDiagnostics.notConnected
        if let companion {
            if companion.capabilities.supportsDiagnostics {
                do { pcEvents = try await companion.companionDiagnostics() } catch { pcStatus = .unavailable }
            } else {
                pcStatus = .notSupported
            }
        }
        var crashes = metrics.saved().compactMap { try? Data(contentsOf: $0) }
        crashes += MXMetricManager.shared.pastDiagnosticPayloads.map { $0.jsonRepresentation() }
        let list = try entries(device: device, connections: connections, iphoneEvents: iphone, pcEvents: pcEvents,
                               pcStatus: pcStatus, crashReports: crashes)
        let target = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("DiagnosticsReport", isDirectory: true)
        let url = try write(list, named: fileName(version: device.appVersion), in: target)
        events.event("report_ready", item: list.count, code: pcStatus == .included ? 1 : 0)
        return url
    }
}

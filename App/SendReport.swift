import Foundation
import SwiftUI

/// Build 80 (NX080-05): "Send report to PC". One tap puts a plain text report into the folder chosen on the paired PC,
/// usually one that Google Drive syncs, so that any AI model that can read the Drive can read it. The iPhone sends its
/// summary and records to the PC, and the PC adds its own; neither app signs in to Google or holds a key.
/// The body holds only what the diagnostics report already allows: numbers, fixed words, versions and the hardware model,
/// and the iPhone's own event records. Nothing is sent without a tap: either "Send report to PC" now, or "Send when the
/// PC connects", which only keeps a dated mark.

// MARK: - What it is about

/// Build 85: the one question before a report is sent, because what is only slow, stuck or looks wrong gives no message.
enum NXReportAbout: String, CaseIterable, Identifiable {
    case error, slow, stuck, looksWrong = "looks_wrong", nothing = "just_send"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .error: return "Error"
        case .slow: return "Slow"
        case .stuck: return "Stuck"
        case .looksWrong: return "Looks wrong"
        case .nothing: return "Just send"
        }
    }
}

/// What one pane shows, for "Looks wrong": the kind of place, the way to it and its sign. Never which folder or which PC.
struct NXPaneFacts {
    let place: NXPlace
    let icon: String
    /// Only to see whether both panes show the same PC. It isn't sent.
    let pc: String?

    init(place: NXPlace, icon: String, pc: String? = nil) {
        self.place = place
        self.icon = icon
        self.pc = pc
    }

    init(_ location: Location, usbConnected: Bool) {
        var pc: String?
        if case let .webdav(session, _) = location, session.capabilities.isCompanion { pc = session.capabilities.peerID }
        self.init(place: .of(location), icon: ConnectionIndicator.route(for: location, usbConnected: usbConnected).map(NXConnectionFacts.name) ?? "none", pc: pc)
    }
}

/// What the screen showed at the tap on "Looks wrong", with its time. The report can go much later, and the screen shows something else
/// then. Fixed words and numbers only, so it can be kept until then.
struct NXReportScreen: Codable, Equatable {
    struct Shown: Codable, Equatable {
        let place: String
        let way: String?
        let icon: String
    }
    /// Milliseconds since 1970.
    let at: Int64
    let panes: [Shown]
    let samePC: Bool?
    let routes: [String]
    let copies: Int

    init(panes: [NXPaneFacts], routes: [ConnectionRoute], copies: Int, at: Date = Date()) {
        self.at = Int64(at.timeIntervalSince1970 * 1000)
        self.panes = panes.prefix(2).map { Shown(place: $0.place.kind.rawValue, way: $0.place.way?.rawValue, icon: NXProblem.word($0.icon)) }
        samePC = panes.count > 1 ? panes[0].pc.map { $0 == panes[1].pc } : nil
        self.routes = routes.map(NXConnectionFacts.name)
        self.copies = copies
    }

    var fields: [String: Any] {
        var out: [String: Any] = ["screen_utc_ms": at, "screen_routes": routes, "running_copies": copies]
        for (letter, pane) in zip(["a", "b"], panes) {
            out["pane_\(letter)_place"] = pane.place
            if let way = pane.way { out["pane_\(letter)_way"] = way }
            out["pane_\(letter)_icon"] = pane.icon
        }
        if let samePC { out["same_pc"] = samePC }
        return out
    }

    /// How many copies run: the one of this iPhone and those that a PC runs with it. One that is paused or over doesn't count.
    /// The PC's are the ones that `pcCopying` counts too, so a save of a PC that isn't heard any more is none, also while its bar still warns.
    static func copies(own: Bool, pc: Set<USBPCCopies.Copy>, saves: [USBPCSaves.Row]) -> Int {
        (own ? 1 : 0) + pc.filter(\.runs).count + saves.filter(\.awake).count
    }
}

// MARK: - The body

extension NXDiagnosticsReport {
    /// The most bytes of one report body: the summary, the last problems and the newest of the other records that fit.
    static let reportLimit = 900_000

    /// The summary on the first line of a report body, field by field from `NXDeviceFacts`, `NXConnectionFacts` and the
    /// Advanced switch. The PC rebuilds it with the same list and drops anything else.
    static func reportSummary(device: NXDeviceFacts, connections: NXConnectionFacts, advanced: Bool, savedSettings: Int,
                              crashReports: Int, about: NXReportAbout? = nil, screen: NXReportScreen? = nil,
                              now: Date = Date(), offsetSeconds: Int = TimeZone.current.secondsFromGMT()) -> [String: Any] {
        var summary: [String: Any] = [
            "kind": "nx_report_summary", "schema": 80, "created_utc_ms": Int64(now.timeIntervalSince1970 * 1000),
            "app_version": device.appVersion, "app_build": device.appBuild, "system": device.system, "model": device.model,
            "battery_percent": device.batteryPercent, "battery_state": device.batteryState, "thermal_state": device.thermalState,
            "low_power": device.lowPowerMode, "free_bytes": device.freeBytes, "total_bytes": device.totalBytes,
            "memory_bytes": NSNumber(value: device.memoryBytes), "system_uptime_s": device.systemUptimeSeconds,
            "network_status": device.network.status, "network_interfaces": device.network.interfaces,
            "network_expensive": device.network.expensive, "network_constrained": device.network.constrained,
            "routes": connections.routes, "usb_cable": connections.usbCable, "wifi_link": connections.wifiLink,
            "pc_browsing": connections.pcBrowsing, "companion_versions": connections.companionVersions,
            "advanced": advanced, "saved_settings": savedSettings, "crash_reports": crashReports,
            "utc_offset_min": offsetSeconds / 60,
        ]
        if let away = connections.away { summary["away"] = away }
        if let about, about != .nothing { summary["sent_for"] = about.rawValue }
        // Without the screen of the tap the report says so. It never takes the one of another moment.
        if about == .looksWrong { summary.merge(screen?.fields ?? ["screen_missing": true]) { kept, _ in kept } }
        return summary
    }

    /// One JSON object on each line: the summary first, then the newest records that fit in `limit` bytes, oldest of those
    /// first. The summary says how many records came and how many older ones were left out. Build 85: the last problems get
    /// their room before the others, so that a long copy never pushes them out.
    static func body(summary: [String: Any], records: Data, limit: Int = reportLimit) -> Data {
        let lines = records.split(separator: 10).filter { !$0.isEmpty }
        func head(_ kept: Int) -> Data {
            var s = summary
            s["records"] = kept
            s["records_left_out"] = lines.count - kept
            var data = (try? JSONSerialization.data(withJSONObject: s, options: [.sortedKeys])) ?? Data("{}".utf8)
            data.append(10)
            return data
        }
        // The counts change the summary's length by a few digits at most.
        let room = limit - head(lines.count).count - 16
        var problems = Set(NXDiagnostics.keptProblems(NXDiagnostics.problems(in: lines))), taken = Set<Int>(), used = 0
        for at in lines.indices.reversed() where problems.remove(Data(lines[at])) != nil && used + lines[at].count + 1 <= room {
            used += lines[at].count + 1
            taken.insert(at)
        }
        for at in lines.indices.reversed() where !taken.contains(at) {
            guard used + lines[at].count + 1 <= room else { break }
            used += lines[at].count + 1
            taken.insert(at)
        }
        var out = head(taken.count)
        for at in taken.sorted() {
            out.append(contentsOf: lines[at])
            out.append(10)
        }
        return out
    }
}

// MARK: - Who makes the body

/// The app registers how to make the body; `GET /_nx_usb/diagnostics` and "Send report to PC" both use it, so the PC gets
/// the same bytes either way.
final class NXReportSource: @unchecked Sendable {
    static let shared = NXReportSource()
    private let lock = NSLock()
    private var maker: (@MainActor (NXReportAbout?, NXReportScreen?) async -> Data)?

    func set(_ make: @escaping @MainActor (NXReportAbout?, NXReportScreen?) async -> Data) {
        lock.withLock { maker = make }
    }

    /// `about`: nil when the PC asks for it.
    func body(about: NXReportAbout? = nil, screen: NXReportScreen? = nil) async -> Data? {
        guard let make = lock.withLock({ maker }) else { return nil }
        return await make(about, screen)
    }
}

// MARK: - The PC's answer

enum NXSendReport {
    enum Outcome: Equatable {
        case sent, noFolder, folderMissing, nameTaken, tooSoon, notTrusted, olderCompanion
        case failed(Int)

        var text: String {
            switch self {
            case .sent: return "Report sent. It is in the report folder on your PC, and Google Drive uploads it from there."
            case .noFolder: return "Choose a report folder on the PC first: NewExplorer Companion, Settings > About > Report folder."
            case .folderMissing: return "The report folder isn't there. Is Google Drive running on the PC?"
            case .nameTaken: return "There is already a file named LATEST-REPORT.md in that folder that NewExplorer didn't make. Rename it or choose another folder."
            case .tooSoon: return "A report was sent a moment ago. Try again in a few seconds."
            case .notTrusted: return "Trust this PC first, then send the report."
            case .olderCompanion: return "Update NewExplorer Companion on the PC, or share the report."
            case .failed(let code): return "The PC couldn't save the report (HTTP \(code)). You can share it instead."
            }
        }
    }

    static func outcome(status: Int, body: Data) -> Outcome {
        let error = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["error"] as? String
        switch (status, error) {
        case (200, _): return .sent
        case (409, "no_folder"): return .noFolder
        case (409, "folder_missing"): return .folderMissing
        case (409, "name_taken"): return .nameTaken
        case (429, _): return .tooSoon
        case (401, _), (403, _): return .notTrusted
        case (404, _), (405, _): return .olderCompanion
        default: return .failed(status)
        }
    }

    // MARK: "Send when the PC connects"

    static let markKey = "reportWhenConnected.v1"
    /// A mark older than this is removed without sending.
    static let markLife: TimeInterval = 7 * 24 * 3600

    private static let markAboutKey = "reportWhenConnected.about", markScreenKey = "reportWhenConnected.screen"

    static func setMark(_ defaults: UserDefaults = .standard, about: NXReportAbout = .nothing, screen: NXReportScreen? = nil, now: Date = Date()) {
        defaults.set(now.timeIntervalSince1970, forKey: markKey)
        defaults.set(about.rawValue, forKey: markAboutKey)
        defaults.set(screen.flatMap { try? JSONEncoder().encode($0) }, forKey: markScreenKey)
    }

    /// Build 85: what the waiting report is about.
    static func markAbout(_ defaults: UserDefaults = .standard) -> NXReportAbout {
        defaults.string(forKey: markAboutKey).flatMap(NXReportAbout.init) ?? .nothing
    }

    /// What the screen showed when the waiting report was asked for.
    static func markScreen(_ defaults: UserDefaults = .standard) -> NXReportScreen? {
        defaults.data(forKey: markScreenKey).flatMap { try? JSONDecoder().decode(NXReportScreen.self, from: $0) }
    }

    static func clearMark(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: markKey)
        defaults.removeObject(forKey: markAboutKey)
        defaults.removeObject(forKey: markScreenKey)
    }

    /// Whether a mark waits. One older than 7 days is removed here.
    static func markWaits(_ defaults: UserDefaults = .standard, now: Date = Date()) -> Bool {
        guard defaults.object(forKey: markKey) != nil else { return false }
        let set = Date(timeIntervalSince1970: defaults.double(forKey: markKey))
        guard now.timeIntervalSince(set) <= markLife, now >= set.addingTimeInterval(-60) else {
            clearMark(defaults)
            return false
        }
        return true
    }
}

// MARK: - Sending

/// Build 80 (R1-06): the PC a report goes to, and how it is sent there. Tests give stand-ins.
struct NXReportTarget {
    /// The PC can take a report.
    let supportsReport: Bool
    /// The connection of an open pane, which may have died meanwhile.
    let fromPane: Bool
    /// Sends; an HTTP answer is an outcome, a connection without an answer throws.
    let send: @MainActor (Data) async throws -> NXSendReport.Outcome
    /// Closes a session made only for this report.
    let close: @MainActor () -> Void

    init(supportsReport: Bool, fromPane: Bool, send: @escaping @MainActor (Data) async throws -> NXSendReport.Outcome,
         close: @escaping @MainActor () -> Void = {}) {
        self.supportsReport = supportsReport
        self.fromPane = fromPane
        self.send = send
        self.close = close
    }

    init(session: WebDAVSession, fromPane: Bool, made: Bool) {
        self.init(supportsReport: session.capabilities.supportsReport, fromPane: fromPane,
                  send: { try await session.sendDiagnosticsReport($0) },
                  close: { if made { session.disconnect() } })
    }
}

/// Sends the report and says what happened. The app gives it how to find the paired PC (the way
/// `makeDiagnosticsReport()` does) and how to make the body.
@MainActor
final class NXReportSender: ObservableObject {
    static let shared = NXReportSender()

    /// Where the tap was, so the answer shows on that page.
    /// The menu at the top of the main screen, or one of the pages in Settings.
    enum Place: Equatable { case menu, settings, logs }

    @Published private(set) var sending = false
    @Published var notice: String?
    /// No PC in reach: offer "Send when the PC connects" or "Share…".
    @Published var offerLater = false
    @Published private(set) var place: Place = .menu
    /// Build 85: "What is it about?" is asked at the button that was tapped.
    @Published var asking = false
    private var about = NXReportAbout.nothing
    /// With "Looks wrong": the screen at the tap.
    private var shown: NXReportScreen?
    /// One line of status while a mark waits.
    @Published private(set) var waiting = false

    /// `true`: a new session only, the cable first, then the Wi-Fi link (R1-06).
    private var findPC: (@MainActor (Bool) async -> NXReportTarget?)?
    /// How the report's body is made; the app's by default, replaced in tests.
    var makeBody: @MainActor (NXReportAbout, NXReportScreen?) async -> Data? = { await NXReportSource.shared.body(about: $0, screen: $1) }
    /// What the screen shows now; set by the app.
    var screen: @MainActor () -> NXReportScreen? = { nil }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        waiting = NXSendReport.markWaits(defaults)
    }

    func configure(findPC: @escaping @MainActor (Bool) async -> NXReportTarget?) {
        self.findPC = findPC
    }

    var statusLine: String? {
        waiting ? "The report will be sent when the PC connects." : nil
    }

    /// "Send report to PC": first the question what it is about.
    func ask(from place: Place) {
        guard !sending else { return }
        self.place = place
        asking = true
    }

    /// An answer to that question.
    func send(from place: Place, about: NXReportAbout = .nothing) {
        guard !sending else { return }
        // Build 80 (R1-06): set before the task starts, so a second tap right after can't start another.
        sending = true
        self.place = place
        self.about = about
        shown = about == .looksWrong ? screen() : nil
        Task { await run(marked: false) }
    }

    /// "Send when the PC connects": a dated mark, and with "Looks wrong" what the screen showed.
    func sendLater() {
        NXSendReport.setMark(defaults, about: about, screen: shown)
        waiting = true
        notice = "The report will be sent once when the PC connects."
    }

    /// The cable or Wi-Fi link to the PC is ready and the app is in front: a waiting mark sends once.
    func linkReady() {
        guard !sending else { return }
        guard NXSendReport.markWaits(defaults) else { waiting = false; return }
        sending = true
        place = .menu
        about = NXSendReport.markAbout(defaults)
        shown = NXSendReport.markScreen(defaults)
        Task { await run(marked: true) }
    }

    /// Ends when the report went or failed; `sending` was set by the caller.
    func run(marked: Bool) async {
        sending = true
        defer { sending = false }
        guard let found = await findPC?(false) else {
            if !marked { offerLater = true }
            return
        }
        defer { found.close() }
        guard found.supportsReport else {
            if !marked { notice = NXSendReport.Outcome.olderCompanion.text }
            return
        }
        guard let body = await makeBody(about, shown) else { return }
        let outcome: NXSendReport.Outcome
        do {
            outcome = try await found.send(body)
        } catch {
            // Build 80 (R1-06): an open pane's connection that gave no answer may have died; one more try over a new
            // session, the cable first, then the Wi-Fi link. An HTTP answer is never tried again.
            if found.fromPane, let fresh = await findPC?(true), fresh.supportsReport {
                defer { fresh.close() }
                outcome = (try? await fresh.send(body)) ?? .failed(0)
            } else {
                outcome = .failed(0)
            }
        }
        NXDiagnostics.shared.event("report_sent", item: marked ? 1 : 0, code: outcome == .sent ? 1 : 0)
        if case let .failed(status) = outcome {
            NXProblem.note(ExplorerError(outcome.text, status: status == 0 ? nil : status, why: status == 0 ? .noAnswer : nil),
                           doing: .sendReport, at: .pc(nil))
        }
        if outcome == .sent, marked || NXSendReport.markWaits(defaults) {
            NXSendReport.clearMark(defaults)
            waiting = false
        }
        // A waiting mark that didn't go through stays until it does, or until 7 days have passed.
        if !marked || outcome == .sent { notice = outcome == .failed(0) ? "The report couldn't reach the PC. You can share it instead." : outcome.text }
    }
}

/// "Send report to PC", above "Share diagnostics report…".
struct SendReportButton: View {
    @ObservedObject var sender: NXReportSender
    let place: NXReportSender.Place
    let share: @MainActor () -> Void

    var body: some View {
        Button {
            sender.ask(from: place)
        } label: {
            HStack {
                Label("Send report to PC", systemImage: "paperplane")
                if sender.sending {
                    Spacer()
                    ProgressView()
                }
            }
        }
        .disabled(sender.sending)
        .modifier(SendReportQuestion(sender: sender, place: place, share: share))
        if let line = sender.statusLine {
            Text(line).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// The answer, shown on the page the tap came from.
struct SendReportNotice: ViewModifier {
    @ObservedObject var sender: NXReportSender
    let here: (NXReportSender.Place) -> Bool

    func body(content: Content) -> some View {
        content
            .accentOnEveryPage()
            .alert("Send report", isPresented: Binding(get: { sender.notice != nil && here(sender.place) },
                                                       set: { if !$0 { sender.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(sender.notice ?? "") }
            .questionWords()
    }
}

/// Build 85: "What is it about?", then the choice when no PC is in reach. Build 81: at the button or the menu that was tapped, because since iOS 26 a
/// question points to the view it belongs to.
struct SendReportQuestion: ViewModifier {
    @ObservedObject var sender: NXReportSender
    let place: NXReportSender.Place
    /// "Share…": the diagnostics report through the share sheet, as it is today.
    let share: @MainActor () -> Void

    func body(content: Content) -> some View {
        content
            .accentOnEveryPage()
            .confirmationDialog("What is the report about?", isPresented: Binding(get: { sender.asking && sender.place == place },
                                                                                 set: { if !$0 { sender.asking = false } }),
                                titleVisibility: .visible) {
                ForEach(NXReportAbout.allCases) { about in
                    Button(about.title) { sender.asking = false; sender.send(from: place, about: about) }
                }
                Button("Cancel", role: .cancel) { sender.asking = false }
            } message: {
                Text("Errors, slow steps and crashes are in the report either way. No names and no addresses.")
            }
            .confirmationDialog("No PC in reach", isPresented: Binding(get: { sender.offerLater && sender.place == place },
                                                                     set: { if !$0 { sender.offerLater = false } }),
                                titleVisibility: .visible) {
                Button("Send when the PC connects") { sender.offerLater = false; sender.sendLater() }
                Button("Share…") { sender.offerLater = false; share() }
                Button("Cancel", role: .cancel) { sender.offerLater = false }
            } message: {
                Text("Connect the PC by cable or Wi-Fi with NewExplorer Companion open, or share the report another way.")
            }
            .questionWords()
    }
}

import Foundation
import SwiftUI

/// Build 80 (NX080-05): "Send report to PC". One tap puts a plain text report into the folder chosen on the paired PC,
/// usually one that Google Drive syncs, so that any AI model that can read the Drive can read it. The iPhone sends its
/// summary and records to the PC, and the PC adds its own; neither app signs in to Google or holds a key.
/// The body holds only what the diagnostics report already allows: numbers, fixed words, versions and the hardware model,
/// and the iPhone's own event records. Nothing is sent without a tap. Build 86: one tap sends it, without a question. When the
/// PC isn't at hand, or the iPhone is outside, a dated mark is kept, and the report goes at home by itself.

// MARK: - What the screen shows

/// What one pane shows: the kind of place, the way to it and its sign. Never which folder or which PC.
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

/// What the screen showed at the tap, with its time. Build 86: it is in every report. The report can go much later, and the screen shows
/// something else then. Fixed words and numbers only, so it can be kept until then.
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
                              crashReports: Int, screen: NXReportScreen? = nil,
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
        // Without the screen of the tap the report says so. It never takes the one of another moment.
        summary.merge(screen?.fields ?? ["screen_missing": true]) { kept, _ in kept }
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
    private var maker: (@MainActor (NXReportScreen?) async -> Data)?
    private var screen: (@MainActor () -> NXReportScreen?)?

    func set(screen: @escaping @MainActor () -> NXReportScreen?, _ make: @escaping @MainActor (NXReportScreen?) async -> Data) {
        lock.withLock { (maker, self.screen) = (make, screen) }
    }

    /// `shown`: what the screen showed at the tap. Nil: an older NewExplorer has kept this report without it.
    func body(_ shown: NXReportScreen?) async -> Data? {
        guard let make = lock.withLock({ maker }) else { return nil }
        return await make(shown)
    }

    /// The PC asks for it: with the screen of now.
    func body() async -> Data? { await body(await screenNow()) }

    @MainActor func screenNow() -> NXReportScreen? { lock.withLock { screen }?() }
}

// MARK: - The PC's answer

enum NXSendReport {
    enum Outcome: Codable, Equatable {
        case sent, noFolder, folderMissing, nameTaken, tooSoon, notTrusted, olderCompanion
        case failed(Int)
        /// Build 86: it has left this iPhone and no answer came, and this Companion can't say whether it has it.
        case noReply
        /// Build 86: the app isn't ready to make one.
        case notMade

        var text: String {
            switch self {
            case .sent: return "Report sent. Saved in the report folder on your PC."
            case .noFolder: return "Choose a report folder on the PC first: NewExplorer Companion, Settings > About > Report folder."
            case .folderMissing: return "The report folder isn't there. Is Google Drive running on the PC?"
            case .nameTaken: return "There is already a file named LATEST-REPORT.md in that folder that NewExplorer didn't make. Rename it or choose another folder."
            case .tooSoon: return "A report was sent a moment ago. Try again in a few seconds."
            case .notTrusted: return "Trust this PC first, then send the report."
            case .olderCompanion: return "Update NewExplorer Companion on the PC, or share the report."
            case .noReply: return "No reply from the PC. The report may already be saved there, so look in its report folder before you send another one."
            case .notMade: return "The report couldn't be made. Try again in a moment."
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

    /// The request can't have reached a PC, so it can go to any other one too.
    static func neverArrived(_ error: Error) -> Bool {
        if error is WebDAVCertificateChallenge { return true }
        guard let code = (error as? URLError)?.code else { return false }
        return [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet].contains(code)
    }

    // MARK: A report that waits

    /// Build 86: a tap whose report hasn't gone yet. It stays until it has.
    struct Kept: Codable, Equatable {
        /// The PC knows by it whether it has the report of this tap already.
        var number = PassedText.newNumber()
        /// What the screen showed at the tap.
        var screen: NXReportScreen?
        /// The PC that may have it already, by its certificate. From then on it goes to no other one.
        var pc: String?
        /// Why the PC didn't take it the last time.
        var why: Outcome?
    }

    static let keptKey = "reportThatWaits.v1"
    /// The time and the screen, as the versions before this one have kept them.
    static let markKey = "reportWhenConnected.v1", markScreenKey = "reportWhenConnected.screen"

    static func keep(_ one: Kept, _ defaults: UserDefaults = .standard) {
        drop(defaults)
        defaults.set(try? JSONEncoder().encode(one), forKey: keptKey)
    }

    static func drop(_ defaults: UserDefaults = .standard) {
        for key in [keptKey, markKey, markScreenKey, "reportWhenConnected.about"] { defaults.removeObject(forKey: key) }
    }

    static func kept(_ defaults: UserDefaults = .standard) -> Kept? {
        if let one = defaults.data(forKey: keptKey).flatMap({ try? JSONDecoder().decode(Kept.self, from: $0) }) { return one }
        guard defaults.object(forKey: markKey) != nil else { return nil }
        // It gets its number now, and keeps it.
        let one = Kept(screen: defaults.data(forKey: markScreenKey).flatMap { try? JSONDecoder().decode(NXReportScreen.self, from: $0) })
        keep(one, defaults)
        return one
    }
}

// MARK: - Sending

/// Build 80 (R1-06): the PC a report goes to, and how it is sent there. Tests give stand-ins.
struct NXReportTarget {
    /// The PC can take a report.
    let supportsReport: Bool
    /// The connection of an open pane, which may have died meanwhile.
    let fromPane: Bool
    /// The PC, by its certificate.
    let pc: String?
    /// Build 86: it confirms a report that it has saved already, when it comes again with the same number.
    let knowsAgain: Bool
    /// Sends the body with the number of the tap; an HTTP answer is an outcome, a connection without an answer throws.
    let send: @MainActor (Data, String) async throws -> NXSendReport.Outcome
    /// Closes a session made only for this report.
    let close: @MainActor () -> Void

    init(supportsReport: Bool, fromPane: Bool, pc: String? = nil, knowsAgain: Bool = true,
         send: @escaping @MainActor (Data, String) async throws -> NXSendReport.Outcome, close: @escaping @MainActor () -> Void = {}) {
        self.supportsReport = supportsReport
        self.fromPane = fromPane
        self.pc = pc
        self.knowsAgain = knowsAgain
        self.send = send
        self.close = close
    }

    init(session: WebDAVSession, fromPane: Bool, made: Bool) {
        self.init(supportsReport: session.capabilities.supportsReport, fromPane: fromPane, pc: session.capabilities.peerID,
                  knowsAgain: session.capabilities.knowsReportsAgain, send: { try await session.sendDiagnosticsReport($0, number: $1) },
                  close: { if made { session.disconnect() } })
    }

    /// Build 86: the open panes that a report may go through, the cable first. Never over Away: from outside the PC takes no report. And only
    /// to a PC that is trusted on both sides and not disconnected. `only`: no other PC than this one.
    @MainActor
    static func panes<S>(_ open: [S], way: (S) -> CompanionLink, pc: (S) -> String?, only: String? = nil, trust: TrustedPCs) -> [S] {
        let may = open.filter { way($0) != .away && mayGo(to: pc($0), only: only, trust) }
        return may.filter { way($0) == .usb } + may.filter { way($0) != .usb }
    }
    @MainActor
    static func mayGo(to pc: String?, only: String? = nil, _ trust: TrustedPCs) -> Bool {
        guard only == nil || CompanionPeer.same(pc, pinned: only), let r = CompanionPeer.normalized(pc).flatMap({ trust.records[$0] }) else { return false }
        return r.state == .trusted && !r.disconnected && !r.pcPaused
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
    @Published private(set) var place: Place = .menu
    /// The report that waits.
    @Published private(set) var kept: NXSendReport.Kept?

    /// A PC of this iPhone that is at hand now, at home. `true`: a new session only, the cable first, then the Wi-Fi link (R1-06).
    /// Build 86: with a certificate no other PC than this one.
    private var findPC: (@MainActor (Bool, String?) async -> NXReportTarget?)?
    /// How the report's body is made; the app's by default, replaced in tests.
    var makeBody: @MainActor (NXReportScreen?) async -> Data? = { await NXReportSource.shared.body($0) }
    /// What the screen shows now.
    var screen: @MainActor () -> NXReportScreen? = { NXReportSource.shared.screenNow() }
    /// Without one a report that is kept would never go. With a certificate: this one is still trusted.
    var hasTrustedPC: @MainActor (String?) -> Bool = { pc in TrustedPCs.shared.records.values.contains { $0.state == .trusted && (pc == nil || $0.fingerprint == pc) } }
    /// The PC takes one report every 5 seconds. One that has waited comes again after this time.
    var pause: UInt64 = 6_000_000_000
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        kept = NXSendReport.kept(defaults)
    }

    func configure(findPC: @escaping @MainActor (Bool, String?) async -> NXReportTarget?) {
        self.findPC = findPC
    }

    nonisolated static let isKept = "The report is kept. It goes to your PC by itself when this iPhone is at home, with everything the app has noted until then."
    nonisolated static let nobody = "No PC is trusted yet. Pair yours in My devices first, then send the report."
    nonisolated static let trustEnded = "A report waited for a PC that isn't trusted any more, so it is gone. Send a new one."
    /// What the PC said to one that waits, and when it goes.
    nonisolated static func waits(_ why: NXSendReport.Outcome) -> String { "A report still waits. \(why.text) It goes the next time you open NewExplorer at home." }

    var statusLine: String? { kept.map { $0.why.map(Self.waits) ?? "A report goes to your PC by itself when this iPhone is at home." } }

    /// "Send report to PC": this tap sends it.
    func send(from place: Place) {
        guard !sending else { return }
        // Build 80 (R1-06): set before the task starts, so a second tap right after can't start another.
        sending = true
        self.place = place
        let one = NXSendReport.Kept(screen: screen())
        Task { await run(one, waited: false) }
    }

    /// The cable or Wi-Fi link to the PC is ready and the app is in front: a report that waits is tried once.
    func linkReady() {
        guard !sending, let one = NXSendReport.kept(defaults) else { return }
        place = .menu
        // No other PC gets it, because this one may have it already.
        if let pc = one.pc, !hasTrustedPC(pc) {
            keep(nil)
            notice = Self.trustEnded
            return
        }
        sending = true
        Task { await run(one, waited: true) }
    }

    private func keep(_ one: NXSendReport.Kept?) {
        if let one { NXSendReport.keep(one, defaults) } else { NXSendReport.drop(defaults) }
        kept = one
    }

    /// No PC has it, as far as this iPhone knows: it waits for the next time at home.
    private func isNotGone(_ one: NXSendReport.Kept, waited: Bool) {
        guard waited || hasTrustedPC(nil) else { notice = Self.nobody; return }
        keep(one)
        if !waited { notice = Self.isKept }
    }

    /// Ends when the report went or failed; `sending` was set by the caller.
    func run(_ report: NXSendReport.Kept, waited: Bool) async {
        sending = true
        defer { sending = false }
        guard let found = await findPC?(false, report.pc) else { return isNotGone(report, waited: waited) }
        defer { found.close() }
        var (one, outcome) = await give(report, to: found, waited: waited)
        // Build 80 (R1-06): an open pane's connection that gave no answer may have died; one more try over a new session, the cable first, then
        // the Wi-Fi link. An HTTP answer is never tried again. Build 86: with the same number, and not with another PC when this one may have it.
        if outcome == nil, found.fromPane, let fresh = await findPC?(true, one.pc) {
            defer { fresh.close() }
            (one, outcome) = await give(one, to: fresh, waited: waited)
        }
        NXDiagnostics.shared.event("report_sent", item: waited ? 1 : 0, code: outcome == .sent ? 1 : 0)
        // No answer: the PC isn't there any more, so the report waits for it.
        guard let outcome else { return isNotGone(one, waited: waited) }
        if case let .failed(status) = outcome {
            NXProblem.note(ExplorerError(outcome.text, status: status), doing: .sendReport, at: .pc(nil))
        }
        switch outcome {
        case .sent:
            keep(nil)
            notice = outcome.text
        case .noReply:
            // Nobody knows, so it doesn't go again by itself.
            if waited { keep(nil) }
            notice = outcome.text
        default:
            // Build 86: one that waits stays, and says why. In a message only when that is new.
            let before = kept?.why
            if var waiting = waited ? one : kept {
                waiting.why = outcome
                keep(waiting)
            }
            if !waited { notice = outcome.text } else if before != outcome { notice = Self.waits(outcome) }
        }
    }

    /// One try with this PC. Nil: no answer. Then `pc` says whether the report can have arrived there.
    private func give(_ one: NXSendReport.Kept, to found: NXReportTarget, waited: Bool) async -> (NXSendReport.Kept, NXSendReport.Outcome?) {
        var one = one
        guard found.supportsReport else { return (one, .olderCompanion) }
        // The app was closed during the last try, and this Companion can't say what has become of it.
        if one.pc != nil, !found.knowsAgain { return (one, .noReply) }
        guard let body = await makeBody(one.screen) else { return (one, waited ? nil : .notMade) }
        // Written down before it goes: when the app is closed meanwhile, the next try asks the same PC.
        let before = one.pc
        one.pc = found.pc
        if waited { keep(one) }
        do {
            var outcome = try await found.send(body, one.number)
            if outcome == .tooSoon, waited {
                try? await Task.sleep(nanoseconds: pause)
                outcome = try await found.send(body, one.number)
            }
            // With any other no it doesn't have it.
            one.pc = outcome == .tooSoon ? before : nil
            return (one, outcome)
        } catch {
            if NXSendReport.neverArrived(error) { one.pc = before; return (one, nil) }
            return (one, found.knowsAgain ? nil : .noReply)
        }
    }
}

/// "Send report to PC", above "Share diagnostics report…".
struct SendReportButton: View {
    @ObservedObject var sender: NXReportSender
    let place: NXReportSender.Place

    var body: some View {
        Button {
            sender.send(from: place)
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

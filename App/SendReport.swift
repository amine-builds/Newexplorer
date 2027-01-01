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

        var text: String { text(on: nil) }

        /// Build 86: with the name of the PC, because there can be two.
        func text(on pc: String?) -> String {
            let at = pc ?? "the PC"
            switch self {
            case .sent: return "Report sent. Saved in the report folder on \(pc ?? "your PC")."
            case .noFolder: return "Choose a report folder on \(at) first: NewExplorer Companion, Settings > About > Report folder."
            case .folderMissing: return "The report folder isn't there. Is Google Drive running on \(at)?"
            case .nameTaken: return "There is already a file named LATEST-REPORT.md in \(pc.map { "the report folder on \($0)" } ?? "that folder") that NewExplorer didn't make. Rename it or choose another folder."
            case .tooSoon: return "A report was sent a moment ago. Try again in a few seconds."
            case .notTrusted: return "Trust \(pc ?? "this PC") first, then send the report."
            case .olderCompanion: return "Update NewExplorer Companion on \(at), or share the report."
            case .noReply: return "No reply from \(at). The report may already be saved there, so look in its report folder before you send another one."
            case .notMade: return "The report couldn't be made. Try again in a moment."
            case .failed(let code): return "\(pc ?? "The PC") couldn't save the report (HTTP \(code)). You can share it instead."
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

    // MARK: The reports that wait

    /// Build 86: a tap whose report hasn't gone yet. It stays until its own answer has come.
    struct Kept: Codable, Equatable {
        /// The PC knows by it whether it has the report of this tap already.
        var number = PassedText.newNumber()
        /// What the screen showed at the tap.
        var screen: NXReportScreen?
        /// The PC that may have it already, by its certificate. From then on it goes to no other one.
        var pc: String?
        /// Why the PC didn't take it the last time.
        var why: Outcome?
        /// And which PC that was.
        var by: String?
    }

    /// So many wait, the newest ones.
    static let most = 5
    static let keptKey = "reportsThatWait.v2"
    /// One more had to wait than can, so the oldest one went, and nobody has read that yet.
    static let goneKey = "reportsThatWait.oneIsGone"
    /// What the versions before this one have kept: one with its number, and before that only the time and the screen.
    static let oneKey = "reportThatWaits.v1", markKey = "reportWhenConnected.v1", markScreenKey = "reportWhenConnected.screen"

    static func keep(_ all: [Kept], _ defaults: UserDefaults = .standard) {
        for key in [oneKey, markKey, markScreenKey, "reportWhenConnected.about"] { defaults.removeObject(forKey: key) }
        if all.isEmpty { defaults.removeObject(forKey: keptKey) } else { defaults.set(try? JSONEncoder().encode(all), forKey: keptKey) }
    }

    /// The oldest first.
    static func kept(_ defaults: UserDefaults = .standard) -> [Kept] {
        func read<T: Decodable>(_ type: T.Type, _ key: String) -> T? { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) } }
        var all = read([Kept].self, keptKey) ?? []
        let before = read(Kept.self, oneKey) ?? (defaults.object(forKey: markKey) == nil ? nil : Kept(screen: read(NXReportScreen.self, markScreenKey)))
        if let before, !all.contains(where: { $0.number == before.number }) { all.insert(before, at: 0) }
        if before != nil || all.count > most {
            // Written down first: when the app is closed right now, nobody knows it otherwise.
            if all.count > most { defaults.set(true, forKey: goneKey) }
            all = Array(all.suffix(most))
            // One without a number gets it now, and keeps it.
            keep(all, defaults)
        }
        return all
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

    /// A report is on its way, or the next one waits for its turn.
    @Published private(set) var sending = false
    /// The number of the tap that has no answer yet. Until then there is no second one.
    @Published private(set) var tap: String?
    /// Nil: read.
    @Published var notice: String? { didSet { if notice == nil, oldValue != nil { isRead() } } }
    @Published private(set) var place: Place = .menu
    /// Every tap without its answer, the oldest first. The one of now is among them, so it is there too when the app is closed meanwhile.
    @Published private(set) var kept: [NXSendReport.Kept]

    /// A PC of this iPhone that is at hand now, at home. `true`: a new session only, the cable first, then the Wi-Fi link (R1-06).
    /// Build 86: with a certificate no other PC than this one.
    private var findPC: (@MainActor (Bool, String?) async -> NXReportTarget?)?
    /// How the report's body is made; the app's by default, replaced in tests.
    var makeBody: @MainActor (NXReportScreen?) async -> Data? = { await NXReportSource.shared.body($0) }
    /// What the screen shows now.
    var screen: @MainActor () -> NXReportScreen? = { NXReportSource.shared.screenNow() }
    /// Without one a report that is kept would never go. With a certificate: this one is still trusted.
    var hasTrustedPC: @MainActor (String?) -> Bool = { pc in TrustedPCs.shared.records.values.contains { $0.state == .trusted && (pc == nil || $0.fingerprint == pc) } }
    /// The PC takes one report every 5 seconds. The next one goes after this time.
    var pause: UInt64 = 6_000_000_000
    private let defaults: UserDefaults
    /// The numbers that are tried now, one after the other.
    private var turns: [String] = []
    /// The number that is on its way.
    private var onTheWay: String?
    /// What has become of the reports, until somebody has read it: first the one of the tap, then the earlier ones.
    private var news: [News] = []
    /// So many of them are in the message that is on the screen. And whether it says that the oldest one is gone.
    private var shown = 0, showsGone = false
    private var hasUntold = false
    /// How a PC is called in My devices.
    var nameOf: @MainActor (String?) -> String? = { pc in MyDevices.shared.rows().first { CompanionPeer.same($0.fingerprint, pinned: pc) }?.titleWithTag }
    /// The PC has said no to these since the last time that all of them had a turn.
    private var refused = Set<String>()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        kept = NXSendReport.kept(defaults)
    }

    func configure(findPC: @escaping @MainActor (Bool, String?) async -> NXReportTarget?) {
        self.findPC = findPC
        // The app was closed before anybody could read it.
        if defaults.bool(forKey: NXSendReport.goneKey) { tell() }
    }

    nonisolated static let triesAgain = "NewExplorer tries again when you open it at home."
    /// One more than can wait.
    nonisolated static let oldestIsGone = "Only the last \(NXSendReport.most) wait, so the oldest one is gone."

    /// What became of one report.
    struct News: Equatable {
        enum End: Equatable {
            case said(NXSendReport.Outcome)
            /// The one of the tap waits. `unconfirmed`: that PC may have it already.
            case kept, unconfirmed
            /// It goes on waiting, because a PC has said no.
            case waits(NXSendReport.Outcome)
            /// No PC is trusted, or not any more the one that the report waited for.
            case nobody, trustEnded
        }
        /// The report's.
        var number = ""
        /// The one of the tap. The others are from earlier ones.
        var isNew = false
        var end: End
        var pc: String?
    }

    /// The report of the tap. Each sentence says that it is this one.
    nonisolated static func words(new end: News.End, on pc: String?) -> String {
        switch end {
        case .said(.sent): return "New report saved in the report folder on \(pc ?? "your PC")."
        case .said(.noReply): return "No reply to the new report from \(pc ?? "your PC"). It may already be saved there, so look in its report folder before you send another one."
        case let .said(no): return "New report not sent. \(no.text(on: pc))"
        case let .waits(no): return "New report not sent yet. \(no.text(on: pc)) \(triesAgain)"
        case .kept: return "New report not sent yet. \(triesAgain) It has the screen of this tap and the latest notes of the app."
        case .unconfirmed: return "New report not confirmed yet by \(pc ?? "your PC"). \(triesAgain)"
        case .nobody, .trustEnded: return "New report not sent. No PC is trusted yet. Pair yours in My devices first, then send it again."
        }
    }

    /// The reports of earlier taps: how many, and on which PC.
    nonisolated static func words(earlier all: [(end: News.End, pc: String?)]) -> [String] {
        func count(_ n: Int) -> String { n == 1 ? "One earlier report" : "\(n) earlier reports" }
        func each(_ end: News.End) -> [(pc: String, count: Int)] {
            var found: [(pc: String, count: Int)] = []
            for one in all where one.end == end {
                let pc = one.pc ?? "your PC"
                if let at = found.firstIndex(where: { $0.pc == pc }) { found[at].count += 1 } else { found.append((pc, 1)) }
            }
            return found
        }
        var words: [String] = []
        let saved = each(.said(.sent))
        if saved.count == 1 { words.append("\(count(saved[0].count)) \(saved[0].count == 1 ? "was" : "were") saved on \(saved[0].pc).") }
        if saved.count > 1 { words.append("Earlier reports: " + saved.map { "\($0.count) saved on \($0.pc)" }.joined(separator: ", ") + ".") }
        for one in each(.said(.noReply)) {
            words.append("\(count(one.count)) got no reply from \(one.pc). \(one.count == 1 ? "It" : "They") may already be saved there, so look in its report folder.")
        }
        let ended = all.filter { $0.end == .trustEnded }.count
        if ended > 0 { words.append("\(count(ended)) waited for a PC that isn't trusted any more, so \(ended == 1 ? "it is" : "they are") gone.") }
        return words
    }

    /// How many wait, and what a PC has said to them. `earlier`: in a message, where the one of the tap can stand too.
    nonisolated static func waits(_ all: [NXSendReport.Kept], earlier: Bool = false, name: (String?) -> String? = { _ in nil }) -> String? {
        guard !all.isEmpty else { return nil }
        var whys: [String] = []
        for one in all { if let why = one.why?.text(on: name(one.by)), !whys.contains(why) { whys.append(why) } }
        let begins = earlier ? (all.count == 1 ? "One earlier report waits." : "\(all.count) earlier reports wait.") : all.count == 1 ? "A report waits." : "\(all.count) reports wait."
        return ([begins] + whys + [triesAgain]).joined(separator: " ")
    }

    /// Under the button. Without the tap of now, which has its own sign.
    var statusLine: String? { Self.waits(kept.filter { $0.number != tap }, name: nameOf) }

    /// "Send report to PC": this tap sends it. Reports that wait go on waiting for their turn meanwhile.
    func send(from place: Place) {
        // Build 80 (R1-06): set before the task starts, so a second tap right after can't start another.
        guard tap == nil else { return }
        let one = NXSendReport.Kept(screen: screen())
        tap = one.number
        self.place = place
        // What stood there about earlier reports, and nobody has read it, comes with the next message.
        for at in news.indices.reversed() where news[at].isNew {
            switch news[at].end {
            case .said(.sent), .said(.noReply), .waits: news[at].isNew = false
            default: news.remove(at: at)
            }
        }
        (shown, showsGone) = (0, false)
        notice = nil
        write(one)
        turns.insert(one.number, at: 0)
        begin()
    }

    /// The cable or Wi-Fi link to the PC is ready and the app is in front: the reports that wait are tried once, one after the other.
    func linkReady() {
        if tap == nil, notice == nil { place = .menu }
        // A second way to the PC a moment later is no reason to ask again after a no.
        if !sending { refused = [] }
        line(up: kept.map(\.number))
        if !turns.isEmpty { begin() }
    }

    private func line(up numbers: [String]) { turns += numbers.filter { $0 != tap && $0 != onTheWay && !turns.contains($0) && !refused.contains($0) } }

    /// Only the report with this number changes.
    private func write(_ one: NXSendReport.Kept) {
        if let at = kept.firstIndex(where: { $0.number == one.number }) { kept[at] = one } else { kept.append(one) }
        NXSendReport.keep(kept, defaults)
    }
    private func drop(_ number: String) {
        kept.removeAll { $0.number == number }
        NXSendReport.keep(kept, defaults)
    }

    /// The same report can have a second answer before anybody has read the first one. Then only the last one counts.
    private func add(_ one: News) {
        hasUntold = true
        guard let at = news.firstIndex(where: { $0.number == one.number }) else { return news.append(one) }
        (news[at].end, news[at].pc) = (one.end, one.pc)
    }

    /// The message with everything that nobody has read yet. The report of the tap stands first, whatever came before its answer.
    private func tell() {
        let new = news.last(where: \.isNew), earlier = news.filter { !$0.isNew }, isGone = defaults.bool(forKey: NXSendReport.goneKey)
        var others = Self.words(earlier: earlier.map { ($0.end, nameOf($0.pc)) })
        // How many that are is counted now.
        if earlier.contains(where: { if case .waits = $0.end { return true } else { return false } }),
           let words = Self.waits(kept.filter { $0.number != new?.number && $0.number != tap }, earlier: true, name: nameOf) { others.append(words) }
        if isGone { others.append(Self.oldestIsGone) }
        let words = [new.map { Self.words(new: $0.end, on: nameOf($0.pc)) }, others.isEmpty ? nil : others.joined(separator: " ")].compactMap { $0 }
        (shown, showsGone, hasUntold) = (news.count, isGone, false)
        if !words.isEmpty { notice = words.joined(separator: "\n\n") }
    }

    private func isRead() {
        news.removeFirst(min(shown, news.count))
        if showsGone { defaults.removeObject(forKey: NXSendReport.goneKey) }
        (shown, showsGone) = (0, false)
    }

    private func begin() {
        guard !sending else { return }
        sending = true
        Task { await work() }
    }

    private func work() async {
        defer { sending = false }
        var silent = Set<String>(), reached = false
        while !turns.isEmpty {
            // The PC has just had one.
            if reached { try? await Task.sleep(nanoseconds: pause) }
            guard !turns.isEmpty else { break }
            let number = turns.removeFirst()
            guard let one = kept.first(where: { $0.number == number }) else { continue }
            onTheWay = number
            defer { onTheWay = nil }
            // No other PC gets it, because this one may have it already.
            if let pc = one.pc, !hasTrustedPC(pc) {
                drop(number)
                add(News(number: number, end: .trustEnded, pc: pc))
                reached = false
                continue
            }
            let isTap = number == tap
            let (after, outcome, pc) = await tryOut(one, isTap: isTap, silent: silent)
            reached = outcome != nil && outcome != .olderCompanion && outcome != .notMade
            NXDiagnostics.shared.event("report_sent", item: isTap ? 0 : 1, code: outcome == .sent ? 1 : 0)
            if isTap { tap = nil }
            guard let outcome else {
                // No PC has it, as far as this iPhone knows: it waits for the next time at home.
                if let pc { silent.insert(pc) }
                if isTap { staysAfterTheTap(after) }
                continue
            }
            if case let .failed(status) = outcome {
                NXProblem.note(ExplorerError(outcome.text, status: status), doing: .sendReport, at: .pc(nil))
            }
            // Of `noReply` nobody knows whether it has arrived, so it doesn't go again by itself.
            if isTap || outcome == .sent || outcome == .noReply {
                drop(number)
                add(News(number: number, isNew: isTap, end: .said(outcome), pc: pc))
                if isTap {
                    tell()
                    // The PC takes reports now, so the older ones have a turn too.
                    if outcome == .sent {
                        refused = []
                        line(up: kept.map(\.number))
                    }
                }
            } else if outcome != .tooSoon {
                // Build 86: one that waits stays, and says why. In a message only when that is new.
                refused.insert(number)
                var waiting = after
                (waiting.why, waiting.by) = (outcome, pc)
                if one.why != outcome { add(News(number: number, end: .waits(outcome), pc: pc)) }
                write(waiting)
            }
        }
        if hasUntold { tell() }
    }

    private func staysAfterTheTap(_ one: NXSendReport.Kept) {
        if hasTrustedPC(nil) {
            write(one)
            if kept.count > NXSendReport.most {
                defaults.set(true, forKey: NXSendReport.goneKey)
                drop(kept[0].number)
            }
            add(News(number: one.number, isNew: true, end: one.pc == nil ? .kept : .unconfirmed, pc: one.pc))
        } else {
            drop(one.number)
            add(News(number: one.number, isNew: true, end: .nobody))
        }
        tell()
    }

    /// One report with its PC, and with a second connection when the first one is dead. No outcome: no answer, or nobody is here. The last one is
    /// the PC that has answered, or else the one that hasn't.
    private func tryOut(_ report: NXSendReport.Kept, isTap: Bool, silent: Set<String>) async -> (NXSendReport.Kept, NXSendReport.Outcome?, String?) {
        func isSilent(_ pc: String?) -> Bool { !isTap && pc.map(silent.contains) == true }
        // This PC has just not answered the report before.
        if isSilent(report.pc) { return (report, nil, nil) }
        guard let found = await findPC?(false, report.pc) else { return (report, nil, nil) }
        defer { found.close() }
        if isSilent(found.pc) { return (report, nil, nil) }
        var (one, outcome) = await give(report, to: found, isTap: isTap)
        // Build 80 (R1-06): an open pane's connection that gave no answer may have died; one more try over a new session, the cable first, then
        // the Wi-Fi link. An HTTP answer is never tried again. Build 86: with the same number, and not with another PC when this one may have it.
        if outcome == nil, found.fromPane, let fresh = await findPC?(true, one.pc) {
            defer { fresh.close() }
            (one, outcome) = await give(one, to: fresh, isTap: isTap)
            if outcome != nil { return (one, outcome, fresh.pc) }
        }
        return (one, outcome, found.pc)
    }

    /// One try with this PC. Nil: no answer. Then `pc` says whether the report can have arrived there.
    private func give(_ one: NXSendReport.Kept, to found: NXReportTarget, isTap: Bool) async -> (NXSendReport.Kept, NXSendReport.Outcome?) {
        var one = one
        guard found.supportsReport else { return (one, .olderCompanion) }
        // The app was closed during the last try, and this Companion can't say what has become of it.
        if one.pc != nil, !found.knowsAgain { return (one, .noReply) }
        guard let body = await makeBody(one.screen) else { return (one, isTap ? .notMade : nil) }
        // Written down before it goes: when the app is closed meanwhile, the next try asks the same PC.
        let before = one.pc
        one.pc = found.pc
        write(one)
        do {
            var outcome = try await found.send(body, one.number)
            if outcome == .tooSoon, !isTap {
                // It doesn't have this one. Written down before the pause, because the app can be closed in it.
                one.pc = before
                write(one)
                try? await Task.sleep(nanoseconds: pause)
                one.pc = found.pc
                write(one)
                outcome = try await found.send(body, one.number)
            }
            // With any other no it doesn't have it.
            one.pc = outcome == .tooSoon ? before : nil
            write(one)
            return (one, outcome)
        } catch {
            if NXSendReport.neverArrived(error) {
                one.pc = before
                write(one)
                return (one, nil)
            }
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
        .disabled(sender.tap != nil)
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

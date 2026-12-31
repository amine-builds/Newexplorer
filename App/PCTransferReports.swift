import Foundation

// What the PC tells this iPhone about the copies it runs, and what the iPhone answers.

// Receiver-reported Save to PC progress; bytes are written on the PC,
// not estimated from preview reads or the phone's socket send buffer.
struct USBPCTransferSnapshot: Sendable, Equatable {
    let id: String
    let started: UInt64
    let attempt: UInt64
    let report: UInt64
    let name: String
    let index: Int
    let count: Int
    let bytes: Int64
    let total: Int64?
    let speed: Int64
    let state: String
    let direction: String
    /// Build 79 (NX079-04): the PC reads the answers to its reports, so a Cancel pressed here reaches it.
    let control: Bool
    /// Items of the save that the PC has kept so far.
    let saved: Int
    /// Why a save stands still, one of `reasons`; empty when it runs or the word isn't known.
    let reason: String
    /// The id of this iPhone's Cancel, given back by the PC once it has it.
    let cancelID: String
    /// Build 85: the certificate of the PC it is from. The report doesn't say it, the key that it came with does. Nil for a PC that
    /// came with the PIN.
    var pc: String?

    nonisolated static let runningStates: Set<String> = ["preparing", "copying", "reconnecting", "verifying",
                                                         // Build 79 (NX079-02, 06)
                                                         "switching", "pausing", "finishing", "publishing"]
    nonisolated static let finalStates: Set<String> = ["done", "failed", "cancelled"]
    nonisolated static let reasons: Set<String> = ["asked", "away", "changed", "check", "denied", "restarted", "disk", "busy"]

    /// The transfer isn't over: it runs or stands still, and can still be cancelled.
    var open: Bool { !Self.finalStates.contains(state) }
    /// Build 79 (NX079-06): bytes move or are about to. A paused transfer is open but not active, so the screen may lock.
    var active: Bool { Self.runningStates.contains(state) }
    func follows(_ previous: Self?) -> Bool {
        if state == "done" {
            if let total, bytes != total { return false }
            // Save finishes the whole queue. Send finishes each upload independently.
            if direction == "iPhone to PC", index != count { return false }
        }
        guard let previous else { return true }
        guard previous.direction == direction else { return false }
        if previous.id != id { return started > previous.started }
        // Incoming Send reports each file separately under the same queue ID.
        // Its next file gets a new clock even when the previous file has just finished.
        guard count == previous.count, (previous.report == 0 && report == 0) || report > previous.report else { return false }
        if direction == "PC to iPhone", index > previous.index {
            return started >= previous.started && (previous.open || previous.state == "done")
        }
        guard previous.open, started == previous.started, index >= previous.index else { return false }
        if index > previous.index { return true }
        if attempt != previous.attempt { return direction == "iPhone to PC" && attempt > previous.attempt }
        if state == "done", let expected = previous.total, bytes != expected { return false }
        return (!open && state != "done") || bytes >= previous.bytes
    }

    /// Build 75 (NX075-08): the phase the bar shows, or nil while bytes are being copied.
    var phaseText: String? {
        switch state {
        case "preparing": return "Preparing…"
        case "reconnecting": return "Reconnecting…"
        case "verifying": return "Verifying…"
        case "switching": return "Moving to the cable…"
        case "pausing": return "Pausing…"
        case "finishing", "publishing": return "Finishing…"
        case "paused": return Self.pausedText(reason)
        default: return nil
        }
    }

    /// What a paused save waits for. It goes on from the PC, so the words say so.
    nonisolated static func pausedText(_ reason: String) -> String {
        switch reason {
        case "away", "restarted": return "Paused · the PC lost the iPhone, press Resume on the PC"
        case "changed": return "Paused · the item changed, see the PC"
        case "check": return "Copied, not checked yet · press Check again on the PC"
        case "denied": return "Paused · this iPhone refused it, see the PC"
        case "disk": return "Paused · the PC couldn't write, see the PC"
        case "busy": return "Paused · another program on the PC uses the file"
        default: return "Paused on the PC"
        }
    }
    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, max(0, Double(bytes) / Double(total)))
    }

    init?(query: [String: String]) {
        guard let id = query["id"], !id.isEmpty, id.count <= 128,
              let started = query["started"].flatMap(UInt64.init),
              let index = query["index"].flatMap(Int.init),
              let count = query["count"].flatMap(Int.init), index > 0, index <= count,
              let bytes = query["bytes"].flatMap(Int64.init), bytes >= 0,
              let speed = query["speed"].flatMap(Int64.init), speed >= 0,
              let state = query["state"], state == "paused" || Self.runningStates.union(Self.finalStates).contains(state)
        else { return nil }
        self.id = id
        guard let attempt = UInt64(query["attempt"] ?? "0"), let report = UInt64(query["report"] ?? "0") else { return nil }
        self.attempt = attempt
        self.report = report
        self.started = started
        self.name = String((query["name"] ?? "File").prefix(512))
        self.index = index
        self.count = count
        self.bytes = bytes
        self.total = query["total"].flatMap(Int64.init).flatMap { $0 >= 0 ? $0 : nil }
        self.speed = speed
        self.state = state
        self.direction = query["direction"] == "PC to iPhone" ? "PC to iPhone" : "iPhone to PC"
        self.control = query["control"] == "1"
        self.saved = min(max(query["saved"].flatMap(Int.init) ?? 0, 0), count)
        self.reason = query["reason"].flatMap { Self.reasons.contains($0) ? $0 : nil } ?? ""
        self.cancelID = query["cancel"].flatMap { NXDiagnostics.validID($0) ? $0.lowercased() : nil } ?? ""
    }
}

// Save timestamps come from the PC. Incoming Send timestamps come from
// the phone. Keep each producer's high-water mark across display expiry.
struct USBPCReportOrder {
    private var latest: [String: USBPCTransferSnapshot] = [:]
    private var visibleDirection: String?

    mutating func accept(_ next: USBPCTransferSnapshot) -> Bool {
        let previous = latest[next.direction]
        guard next.follows(previous) else { return false }
        latest[next.direction] = next
        // An intervening job owns the bar. Its predecessor cannot reclaim it.
        if visibleDirection != next.direction, previous?.id == next.id { return false }
        visibleDirection = next.direction
        return true
    }
}

/// Build 85: the copies that a PC runs with this iPhone, each by its PC and its job: what a PC sends here, and the saves of a Companion before
/// Build 79 (a newer one's are in `USBPCSaves`). One bar shows only the newest of them (`USBPCReportOrder`), and an older one that still runs
/// never gets it back. So whatever has to wait for the last one asks here: the Wi-Fi link, the screen, the app in the background and the
/// number in the report. Each job lives from its own updates.
struct USBPCCopies {
    struct Copy: Hashable, Sendable {
        let pc: String?
        let job: String
        let sends: Bool
        /// False once it has ended. It stays for a moment, because the last answer may still be on its way to the PC.
        let runs: Bool
    }
    /// Without an update for this long the PC isn't heard any more.
    static let silence: TimeInterval = 8
    /// How long one that has ended stays, as its bar does.
    static let shown: TimeInterval = 3
    /// In the background a copy that isn't heard any more keeps its link for this long. A PC goes on by itself when Wi-Fi is back: it waits
    /// 62 seconds for the iPhone, up to three times in a row in a save and five times in a send.
    static let patience: TimeInterval = 6 * 60
    /// For this long an update that comes late can't start a job again that has ended.
    static let remembered: TimeInterval = 15 * 60

    private struct Job: Hashable { let pc: String?, id: String, sends: Bool }
    private struct Entry {
        let last: USBPCTransferSnapshot
        let heard: TimeInterval
        /// A send reports each file by itself. Until the last one has arrived the job goes on.
        var runs: Bool { last.active || (last.state == "done" && last.index < last.count) }
        var ends: TimeInterval { heard + (runs ? USBPCCopies.silence : USBPCCopies.shown) }
    }
    private var entries: [Job: Entry] = [:]

    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    mutating func receive(_ next: USBPCTransferSnapshot, at now: TimeInterval = USBPCCopies.now()) {
        let job = Job(pc: next.pc, id: next.id, sends: next.direction == "PC to iPhone")
        let last = entries[job]?.last
        if job.sends, let last {
            // This iPhone gives every file, and every new try of one, a start of its own. After the end of one only the next one counts.
            guard next.started > last.started || (next.started == last.started && last.open) else { return }
        }
        guard job.sends || next.follows(last) else { return }
        entries[job] = Entry(last: next, heard: now)
        entries = entries.filter { now - $0.value.heard < Self.remembered }
    }

    /// The jobs that run, and those that have ended a moment ago.
    func here(at now: TimeInterval = USBPCCopies.now()) -> Set<Copy> {
        Set(entries.filter { now < $0.value.ends }.map { Copy(pc: $0.key.pc, job: $0.key.id, sends: $0.key.sends, runs: $0.value.runs) })
    }

    /// Whose jobs aren't over: one that runs until nothing was heard of it for `quiet`, one that has ended for its moment.
    func open(for quiet: TimeInterval, at now: TimeInterval = USBPCCopies.now()) -> [String?] {
        entries.filter { now - $0.value.heard < ($0.value.runs ? quiet : Self.shown) }.map(\.key.pc)
    }

    /// When the next one of them goes if nothing more is heard of it.
    func nextEnd(after now: TimeInterval = USBPCCopies.now()) -> TimeInterval? {
        entries.values.map(\.ends).filter { $0 > now }.min()
    }
}

/// Build 79 (NX079-04): the Save to PC jobs of a PC that reads the answers to its reports, each with its own Cancel. A
/// send to this iPhone that starts meanwhile, or a bar that goes away, never takes that Cancel with it.
///
/// Every report is answered at once, on the connection it came on: with the job's id, with this iPhone's Cancel for
/// that job until the PC says how the job ended, and with "last" once the end is known here. Only the PC decides what
/// happens. A tap is shown as Cancelling, and as cancelled only when the PC's last report says so.
final class USBPCSaves: @unchecked Sendable {
    /// Added to the server's features, so the PC knows that it may use Build 79's words and that its reports are answered.
    static let feature = "save-control-v1"
    /// Without a report for this long the PC isn't heard: the time stands still and a Cancel isn't confirmed.
    static let silence: TimeInterval = 8
    /// A save that isn't heard of any more leaves the screen after this long. It comes back with the next report.
    static let forgotten: TimeInterval = 60
    /// How long the end stays in sight, and the end after a Cancel.
    static let shown: TimeInterval = 3, shownAfterCancel: TimeInterval = 8
    /// The PC repeats its last report for ten minutes until it is answered.
    static let remembered: TimeInterval = 15 * 60

    /// The answer to one report.
    struct Reply: Equatable, Sendable {
        let job: String
        /// This iPhone's Cancel for the job, sent until the job is over. The PC acts on each id once.
        let cancel: String
        /// The last report has arrived, so the PC can stop sending it.
        let last: Bool
        /// How the job ended after a Cancel here, told once: 1 cancelled, 2 it was already saved, 3 failed.
        var settled = 0

        var json: [String: Any] {
            var out: [String: Any] = ["ok": true, "job": job]
            if !cancel.isEmpty { out["cancel"] = cancel }
            if last { out["last"] = true }
            return out
        }
    }

    /// One bar on the screen.
    struct Row: Identifiable, Equatable, Sendable {
        let snapshot: USBPCTransferSnapshot
        /// What stands where the speed would, or nil for the speed.
        let line: String?
        let canCancel: Bool
        /// Cancel was pressed and the PC hasn't said how it ended.
        let cancelling: Bool
        /// The bar can be put away: nothing is heard of this job, so its end may never be known here.
        let canHide: Bool
        /// Bytes are moving as far as this iPhone knows, so the screen stays awake.
        let awake: Bool
        var id: String { snapshot.id }
    }

    private struct Entry {
        var snapshot: USBPCTransferSnapshot
        var heard: TimeInterval
        var ended: TimeInterval?
        var cancel = ""
        var hidden = false
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func receive(_ next: USBPCTransferSnapshot, at now: TimeInterval = USBPCSaves.now()) -> Reply {
        lock.withLock {
            forget(now)
            var entry = entries[next.id] ?? Entry(snapshot: next, heard: now)
            var settled = 0
            // Reports come over two links. An older one never undoes a newer one, and nothing follows the end.
            if entry.snapshot.open, entries[next.id] == nil || next.report > entry.snapshot.report {
                entry.snapshot = next
                entry.hidden = false
                // NewExplorer was started again after the tap: the PC still knows of it.
                if entry.cancel.isEmpty { entry.cancel = next.cancelID }
            }
            if !entry.snapshot.open, entry.ended == nil {
                entry.ended = now
                if !entry.cancel.isEmpty { settled = entry.snapshot.state == "cancelled" ? 1 : (entry.snapshot.state == "done" ? 2 : 3) }
            }
            entry.heard = now
            entries[next.id] = entry
            let open = entry.snapshot.open
            return Reply(job: next.id, cancel: open ? entry.cancel : "", last: !open, settled: settled)
        }
    }

    /// Cancel was pressed here. True the first time; pressing it again changes nothing.
    func cancel(_ job: String) -> Bool {
        lock.withLock {
            guard var entry = entries[job], entry.snapshot.open, entry.cancel.isEmpty else { return false }
            entry.cancel = NXDiagnostics.newID()
            entry.hidden = false
            entries[job] = entry
            return true
        }
    }

    /// The bar was put away. The Cancel stays, for when the PC is heard again.
    func hide(_ job: String) {
        lock.withLock { entries[job]?.hidden = true }
    }

    func removeAll() { lock.withLock { entries.removeAll() } }

    /// The bars to show now, the oldest job first.
    func rows(at now: TimeInterval = USBPCSaves.now()) -> [Row] {
        lock.withLock {
            forget(now)
            return entries.values.compactMap { Self.row($0, now) }.sorted {
                $0.snapshot.started != $1.snapshot.started ? $0.snapshot.started < $1.snapshot.started : $0.id < $1.id
            }
        }
    }

    /// Whose saves aren't over, as in `USBPCCopies`. One that is paused waits for a person, so it has a minute at least. A bar that was put away
    /// changes nothing: the PC may still have to hear the Cancel.
    func open(for quiet: TimeInterval, at now: TimeInterval = USBPCSaves.now()) -> [String?] {
        lock.withLock {
            entries.values.filter { entry in
                let asked = !entry.cancel.isEmpty
                if let ended = entry.ended { return now - ended < (asked ? Self.shownAfterCancel : Self.shown) }
                return now - entry.heard < (entry.snapshot.active || asked ? quiet : max(quiet, Self.forgotten))
            }.map(\.snapshot.pc)
        }
    }

    private static func row(_ entry: Entry, _ now: TimeInterval) -> Row? {
        let snapshot = entry.snapshot, asked = !entry.cancel.isEmpty
        if entry.hidden { return nil }
        guard snapshot.open else {
            guard now - (entry.ended ?? now) < (asked ? shownAfterCancel : shown) else { return nil }
            return Row(snapshot: snapshot, line: ending(snapshot, asked: asked), canCancel: false, cancelling: false,
                       canHide: false, awake: false)
        }
        let quiet = now - entry.heard, silent = quiet >= silence
        // A Cancel without an answer stays in sight until the PC is heard or the person puts it away.
        guard asked || quiet < forgotten else { return nil }
        let line: String?
        if asked {
            line = silent ? "Cancel not confirmed · the PC isn't answering" : "Cancelling…"
        } else {
            line = silent ? "Waiting for the PC…" : snapshot.phaseText
        }
        return Row(snapshot: snapshot, line: line, canCancel: !asked, cancelling: asked, canHide: asked && silent,
                   awake: snapshot.active && !silent)
    }

    private static func ending(_ snapshot: USBPCTransferSnapshot, asked: Bool) -> String {
        let kept = snapshot.count > 1 ? " · \(snapshot.saved) of \(snapshot.count) saved" : ""
        switch snapshot.state {
        case "cancelled": return "Cancelled" + kept
        case "failed": return "Failed" + kept
        default: return asked ? "Already saved, too late to cancel" : "Done"
        }
    }

    /// Called with the lock held. A Cancel that the PC may still have to hear is kept, also when its bar was put away.
    private func forget(_ now: TimeInterval) {
        entries = entries.filter { _, entry in
            now - entry.heard < Self.remembered || (entry.snapshot.open && !entry.cancel.isEmpty)
        }
        if entries.count > 32 {
            for (id, _) in entries.sorted(by: { $0.value.heard < $1.value.heard }).prefix(entries.count - 32) { entries[id] = nil }
        }
    }
}

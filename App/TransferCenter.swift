import SwiftUI
import UIKit
import OSLog

// Reference-counted idle-timer keeper so long transfers, speed tests, scans and archive work don't dim or lock the phone.
@MainActor
final class ScreenWakeLock: ObservableObject {
    static let shared = ScreenWakeLock()
    nonisolated static let enabledKey = "keepScreenAwake.v1"

    private let defaults: UserDefaults
    private let applyIdleTimer: (Bool) -> Void
    private var tokens = Set<UUID>()

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Self.enabledKey)
            sync()
        }
    }

    /// Build 79 (NX079-10): "Keep screen awake" pressed on the main screen. Never saved: off at every start, and off again
    /// once NewExplorer has left the screen. It works beside the setting above; neither one turns the other off.
    @Published var manual = false { didSet { sync() } }

    var isKeepingAwake: Bool { manual || (enabled && !tokens.isEmpty) }
    var activeCount: Int { tokens.count }

    /// The app went to the background (not only behind Control Center or a banner).
    func leftScreen() { if manual { manual = false } }

    init(defaults: UserDefaults = .standard,
         applyIdleTimer: ((Bool) -> Void)? = nil) {
        self.defaults = defaults
        self.applyIdleTimer = applyIdleTimer ?? { UIApplication.shared.isIdleTimerDisabled = $0 }
        if defaults.object(forKey: Self.enabledKey) == nil {
            self.enabled = true
        } else {
            self.enabled = defaults.bool(forKey: Self.enabledKey)
        }
    }

    @discardableResult
    func acquire() -> UUID {
        let token = UUID()
        tokens.insert(token)
        sync()
        return token
    }

    func release(_ token: UUID) {
        guard tokens.remove(token) != nil else { return }
        sync()
    }

    private func sync() {
        applyIdleTimer(isKeepingAwake)
    }
}

// Rolling, monotonic byte-rate measurement. A pause or stalled callback invalidates the ETA.
// Build 83 (NX083-02): the bytes come piece by piece, so the time between two pieces isn't measured against the clock: the speed is
// that of the samples, and it stays as it is until the next bytes.
struct TransferRate {
    /// How far back the samples go.
    static let window: TimeInterval = 8
    /// So long without new bytes means "Waiting for data…".
    static let patience: TimeInterval = 5
    /// One for each time that bytes were added, after the starting point.
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    private var lastAdvance: TimeInterval?
    private var lastBytes: Int64 = 0
    private var started: TimeInterval?
    private(set) var bytesPerSecond: Double?
    private(set) var stalled = false

    mutating func reset(bytes: Int64, now: TimeInterval) {
        samples = [(now, bytes)]
        lastBytes = bytes
        lastAdvance = nil
        started = now
        bytesPerSecond = nil
        stalled = false
    }

    mutating func observe(bytes: Int64, now: TimeInterval) {
        if started == nil || bytes < lastBytes || now < (samples.last?.time ?? now) {
            reset(bytes: bytes, now: now)
            return
        }
        guard bytes > lastBytes else {
            if now - (lastAdvance ?? started ?? now) >= Self.patience {
                stalled = true
                bytesPerSecond = nil
            }
            return
        }
        if stalled {
            reset(bytes: bytes, now: now)
            return
        }
        lastAdvance = now
        lastBytes = bytes
        samples.append((now, bytes))
        // Keep a short rolling window, plus the sample immediately before its boundary.
        while samples.count > 2 && samples[1].time <= now - Self.window { samples.removeFirst() }
        guard let first = samples.first, now - first.time >= 0.75 else {
            bytesPerSecond = nil
            return
        }
        bytesPerSecond = Double(bytes - first.bytes) / (now - first.time)
    }

    func remaining(bytes: Int64, total: Int64?) -> TimeInterval? {
        guard let total, total > bytes, let rate = bytesPerSecond, rate.isFinite, rate > 0 else { return nil }
        return Double(total - bytes) / rate
    }

    /// Build 83 (section 4): how long speed has been continuously measured without stall or reset.
    func measuredDuration(now: TimeInterval) -> TimeInterval {
        guard !stalled, bytesPerSecond != nil, let started else { return 0 }
        return max(0, now - started)
    }

    static func speedText(_ rate: Double) -> String {
        String(format: "%.2f MB/s", rate / 1_000_000)
    }

    static func etaText(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 365 * 24 * 3600 else { return "ETA unavailable" }
        let n = Int(ceil(seconds))
        if n >= 3600 { return String(format: "%d h %02d min", n / 3600, (n % 3600) / 60) }
        if n >= 60 { return String(format: "%d min %02d s", n / 60, n % 60) }
        return "\(n) s"
    }
}

// Runs a copy or move in the background: progress, Cancel, and the question asked when a name already exists.
// Coalesce meter updates instead of allowing slow telemetry requests to queue up.
// Never let a disconnected desktop interrupt or delay a file transfer.
@MainActor
private final class CompanionProgressReporter {
    private let id = UUID().uuidString
    private let peers: [(WebDAVSession, String)]
    private var pending: [URLQueryItem]?
    private var sending = false
    private var lastSent: TimeInterval = 0
    /// Build 86: the copy, for `AwayLock`.
    private let user: ObjectIdentifier

    init(origin: Location, homes: [String: Location], destination: Location, user: ObjectIdentifier) {
        self.user = user
        var found: [(WebDAVSession, String)] = []
        func add(_ location: Location, direction: String) {
            guard case let .webdav(session, _) = location, session.supportsTransferStatus else { return }
            if let i = found.firstIndex(where: { $0.0 === session }) {
                if found[i].1 != direction { found[i].1 = "PC to PC" }
            } else { found.append((session, direction)) }
        }
        add(destination, direction: "iPhone to PC")
        add(origin, direction: "PC to iPhone")
        for home in homes.values { add(home, direction: "PC to iPhone") }
        peers = found
    }

    func submit(name: String, index: Int, count: Int, bytes: Int64, total: Int64?, speed: Double?, state: String, force: Bool = false) {
        guard !peers.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastSent >= 0.6 else { return }
        lastSent = now
        let values: [(String, String)] = [
            ("id", id), ("name", String(name.prefix(512))), ("index", String(index)), ("count", String(count)),
            ("bytes", String(max(0, bytes))), ("total", total.map { String(max(0, $0)) } ?? ""),
            ("speed", String(max(0, min(speed ?? 0, 1e12)))), ("state", state)
        ]
        pending = values.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard !sending else { return }
        sending = true
        Task {
            while let next = pending {
                pending = nil
                let targets = peers, user = self.user
                await withTaskGroup(of: Void.self) { group in
                    for (session, direction) in targets {
                        let query = next + [URLQueryItem(name: "direction", value: direction)]
                        group.addTask { await AwayLock.$user.withValue(user) { await session.publishTransferStatus(query) } }
                    }
                }
            }
            sending = false
        }
    }
}

/// Build 83 (NX083-02): what a copy runs through. A Companion says which link its requests go over now.
enum TransferWay: Equatable {
    case onPC, usb, wifi, away, smb, sftp, webdav

    init(_ link: CompanionLink) {
        switch link {
        case .usb: self = .usb
        case .wifi: self = .wifi
        case .away: self = .away
        }
    }

    var text: String {
        switch self {
        case .onPC: return "On the PC"
        case .usb: return "USB · Companion"
        case .wifi: return "Wi-Fi · Companion"
        case .away: return "Away"
        case .smb: return "SMB"
        case .sftp: return "SFTP"
        case .webdav: return "WebDAV"
        }
    }
}

/// Build 75 (NX075-08): what a running transfer is doing, shown before the speed and time left.
enum TransferPhase: Equatable {
    case preparing
    /// Nil: only on this iPhone.
    case transferring(TransferWay?)
    case reconnecting
    case verifying

    var text: String {
        switch self {
        case .preparing: return "Preparing…"
        case .transferring(let way): return way?.text ?? "Transferring"
        case .reconnecting: return "Reconnecting…"
        case .verifying: return "Verifying…"
        }
    }

    /// Bytes start flowing again after these, so the speed is measured afresh.
    var restartsRate: Bool { self == .preparing || self == .reconnecting }

    /// Build 83 (NX083-02): `sent` is true once the first piece has left. "Preparing…" doesn't wait until it is confirmed.
    static func of(bytes: Int64, sent: Bool = false, reconnecting: Bool, verifying: Bool, link: TransferWay?) -> TransferPhase {
        if reconnecting { return .reconnecting }
        if verifying { return .verifying }
        if bytes <= 0 && !sent { return .preparing }
        return .transferring(link)
    }
}

@MainActor
final class TransferCenter: ObservableObject {
    private let logger = Logger(subsystem: "NewExplorer", category: "Transfer")
    enum CancelOrigin: String { case user, system }
    struct Prompt: Identifiable {
        let id = UUID()
        let name: String
        let place: String
        let more: Bool
        // False when the PC can't check the file, so only Keep both, Skip and Stop are offered.
        var canReplace = true
        // Why Replace isn't offered, or what it does here with an old folder.
        var note: String?
        // False on a PC running NewExplorer for a folder or a move within the PC: Replace is chosen one at a time.
        var canReplaceAll = true
        /// Build 86: this one isn't about a name. A copy that began at home asks whether it goes on from outside, with these words.
        var away: String?
        /// Build 87: size and date of both.
        var sides: NameSides?
        /// "Replace" can be chosen now. With "Do this for all" it can't where each Replace is chosen one at a time.
        func replaces(forAll: Bool) -> Bool { canReplace && (!forAll || canReplaceAll) }
    }
    struct Report {
        // Items handled (done or skipped) before the transfer ended; the rest weren't finished.
        var finished = 0
        var done = 0
        var skipped = 0
        var cancelled = false
        var stopped = false
        var failure: String?
        /// Build 75 (NX075-08): the last item may or may not have been written (TransferUncertain).
        var uncertain = false
        var bytes: Int64 = 0
        var elapsed: TimeInterval = 0
        /// Build 84: where a Replace on a server has left names that the person has to know.
        var replaced: [(name: String, end: ReplaceEnd)] = []
        /// For the line at the end.
        var oldFolders: String? { ReplaceWords.oldFolders(replaced.map(\.end)) }
        /// For the message at the end: the failure, and what has stayed under another name.
        var message: String? {
            let words = [failure, ReplaceWords.together(replaced.compactMap { ReplaceWords.atTheEnd($0.name, $0.end) })].compactMap { $0 }
            return words.isEmpty ? nil : words.joined(separator: "\n")
        }

        var averageBytesPerSecond: Double? {
            guard bytes > 0, elapsed >= 0.25 else { return nil }
            return Double(bytes) / elapsed
        }
    }
    @Published private(set) var running = false
    @Published private(set) var title = ""
    @Published private(set) var detail = ""
    @Published private(set) var fraction: Double?
    @Published private(set) var timing = ""
    /// Build 83 (section 4): "With the cable: about …" shown only in TransferBar while over Wi-Fi.
    @Published private(set) var cableHint = ""
    @Published private(set) var prompt: Prompt? { didSet { asking = prompt != nil } }
    // Drives the question. Closing it without a choice stops; a tapped choice clears the prompt first,
    // so the check below finds nothing left to answer.
    @Published var asking = false {
        didSet {
            guard !asking, let id = prompt?.id else { return }
            Task { [weak self] in
                guard let self, self.prompt?.id == id else { return }
                if self.prompt?.away != nil { self.goOnFromOutside(false) } else { self.choose(.stop, forAll: false) }
            }
        }
    }
    /// How many viewers are open. A viewer lies over the main screen, and both have a bar for the transfer.
    @Published var viewers = 0
    /// Build 86: stays while the question closes, so its first line doesn't change meanwhile.
    private(set) var promptTitle = ConflictQuestion.title
    private var answer: CheckedContinuation<ConflictChoice, Never>?
    private var always: ConflictChoice?
    // Replace all on a PC that checks revisions: what each remaining final name held when it was chosen.
    // nil when Replace all isn't bound to revisions (other destinations keep their behaviour).
    private var replaceAllBaseline: [String: ReplaceBaselineState]?
    // Recorded just before a question that offers Replace all; kept only if Replace all is chosen.
    private var pendingBaseline: [String: ReplaceBaselineState]?
    /// Build 84: Replace all on a network drive counts only for what stood in the list of its question.
    private var replaceAllList: ListedClash?
    private var pendingList: ListedClash?
    /// Build 87: size and date of both, for the question that comes next.
    private var pendingSides: NameSides?
    // The listing and revision checks made for earlier questions in this transfer, so later questions
    // don't repeat them. Never used to change a Replace all that was already chosen.
    private var baselineMemo = ReplaceBaselineMemo()
    private var meter = TransferMeter()
    private var promptStartedAt: TimeInterval?
    /// Questions and a paused batch, from when to when. They count for no speed.
    private var pauses: [ClosedRange<TimeInterval>] = []
    /// Build 86: of these the ones in which a question of this copy was open.
    private var answerTime: TimeInterval = 0
    private var pausedDuration: TimeInterval { pauses.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }

    /// Build 79 (NX079-06): a batch can stand still between two items, never in the middle of one: the item before is
    /// finished and nothing of the next one has begun. A folder is one item.
    enum BatchPause: Equatable { case none, asked, paused }
    @Published private(set) var batchPause = BatchPause.none
    private var held: CheckedContinuation<Void, Never>?
    /// Bytes are moving or about to; a paused batch still runs, but nothing moves.
    var moving: Bool { running && batchPause != .paused && !isHeld }
    /// Build 86: the copy began at home, nothing answers there any more, and it doesn't go on from outside without a yes.
    @Published private(set) var isHeld = false
    var canGoOnNow: Bool { meter.away?.canGoOn == true }
    private var wake: TransferWakeHolder?
    /// The words of the pause button, or nil when there is no item after this one to wait before.
    var pauseLabel: String? {
        guard running, batchPause == .none, !isHeld, items.indices.contains(position + 1), !meter.isCancelled else { return nil }
        return items[position].isFolder ? "Pause after this folder" : "Pause after this item"
    }

    struct Waiting: Identifiable {
        let id = UUID()
        let title: String
        let begin: () -> Void
        let removed: () -> Void
    }
    @Published private(set) var waiting: [Waiting] = []
    private var idleActions: [@MainActor () -> Void] = []

    /// Defer temporary source cleanup until the active transfer and its queue drain.
    func whenIdle(_ action: @escaping @MainActor () -> Void) {
        if running || !waiting.isEmpty { idleActions.append(action) }
        else { action() }
    }
    func removeWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let job = waiting.remove(at: index)
        job.removed()
    }

    private var items: [Entry] = []
    private var position = 0
    private var total: Int64?
    /// Build 75 (NX075-02, F-08): the running transfer, so Cancel stops the network request in flight
    /// at once instead of waiting for the current chunk to finish.
    private var activeTask: Task<Void, Never>?
    /// Build 75 (F-09): each item's planned size once all are measured, and the bytes of the items
    /// finished before the current one.
    private var plannedSizes: [Int64?]?
    private var finishedBytes: Int64 = 0
    private var rate = TransferRate()
    private var cableEstimate = NXCableEstimate()
    private var cableTarget: (peerID: String, direction: NXRouteSpeeds.Direction)?
    private var verb = ""
    private var diagnosticID = ""
    private var lastSample: TimeInterval = 0
    private var companionProgress: CompanionProgressReporter?
    /// Build 75 (NX075-08): the phase last shown, the route the bytes take and how the transfer was stopped.
    private(set) var phase: TransferPhase = .preparing
    private var routeLink: @MainActor () -> CompanionLink? = { nil }
    /// Build 83 (NX083-02): what the bar says the copy runs through.
    private var way: @MainActor () -> TransferWay? = { nil }
    /// Build 83 (section 4, rule 3): every connection route used by the currently running transfer.
    private var activeRoutesProvider: @MainActor () -> [ConnectionRoute] = { [] }
    var activeConnectionRoutes: [ConnectionRoute] { running ? activeRoutesProvider() : [] }
    private var startedAt: TimeInterval = 0
    private var stoppedBy: CancelOrigin?
    private var notifyProgress = (finished: 0, count: 0)
    private let notifications: TransferNotifications

    init(notifications: TransferNotifications? = nil) {
        self.notifications = notifications ?? .shared
    }

    // homes gives the folder of items found by a search inside subfolders; other items come from origin.
    func start(_ items: [Entry], from origin: Location, homes: [String: Location] = [:], to destination: Location, move: Bool,
               finished: @escaping @MainActor (Report) -> Void) {
        guard !items.isEmpty else { return }
        if running {
            let title = (move ? "Move " : "Copy ") + items[0].name + " → " + destination.title
            waiting.append(Waiting(title: title, begin: { [weak self] in
                self?.start(items, from: origin, homes: homes, to: destination, move: move, finished: finished)
            }, removed: {
                var report = Report()
                report.cancelled = true
                finished(report)
            }))
            return
        }
        running = true
        let operation = NXDiagnostics.newID()
        diagnosticID = operation
        lastSample = ProcessInfo.processInfo.systemUptime
        NXDiagnostics.shared.event(move ? "move_prepare" : "copy_prepare", id: operation, item: items.count)
        let wake = TransferWakeHolder(lock: .shared)
        wake.update(active: true)
        self.wake = wake
        isHeld = false
        always = nil
        replaceAllBaseline = nil
        pendingBaseline = nil
        replaceAllList = nil
        pendingList = nil
        baselineMemo = ReplaceBaselineMemo()
        promptStartedAt = nil
        pauses = []
        answerTime = 0
        batchPause = .none
        meter = TransferMeter()
        meter.away = AwayChoice(began: WiFiStatus.shared.network)
        self.items = items
        position = 0
        total = nil
        verb = move ? "Moving" : "Copying"
        title = "\(verb)…"
        detail = ""
        fraction = nil
        timing = TransferPhase.preparing.text
        phase = .preparing
        // Build 80 (NX080-07): set here, before the task runs, because pauseAfterItem() and showProgress() can read it
        // first. Left at 0 the copy looked very old, and iOS asked about notifications at once.
        startedAt = ProcessInfo.processInfo.systemUptime
        stoppedBy = nil
        notifyProgress = (0, items.count)
        if Self.staysOnPC(origin: origin, destination: destination, move: move) {
            meter.setOnPC(true)
        }
        routeLink = Self.routeLink(origin: origin, destination: destination)
        way = Self.way(origin: origin, destination: destination, move: move, meter: meter)
        activeRoutesProvider = Self.activeRoutes(origin: origin, destination: destination)
        // Build 86: a copy that begins from outside has nothing to ask.
        if activeRoutesProvider().contains(.away) { meter.away?.answer(goOn: true) }
        rate = TransferRate()
        cableEstimate = NXCableEstimate()
        cableHint = ""
        cableTarget = Self.companionTarget(origin: origin, destination: destination, move: move)
        let meter = self.meter, user = ObjectIdentifier(self)
        companionProgress = CompanionProgressReporter(origin: origin, homes: homes, destination: destination, user: user)
        companionProgress?.submit(name: items[0].name, index: 1, count: items.count, bytes: 0, total: nil, speed: nil, state: "preparing", force: true)
        askForBackgroundTime()
        TransferLiveActivity.shared.begin(verb: verb, title: items.count == 1 ? "\(verb) \(items[0].name)" : "\(verb) \(items.count) items")
        activeTask = Task {
            defer { wake.update(active: false) }
            var report = Report()
            let onPC = await Self.staysOnPCOverAnyWay(origin: origin, destination: destination, move: move)
            if onPC {
                meter.setOnPC(true)
                cableTarget = nil
            }
            // Build 75 (NX075-02, F-09): sizes are measured beside the transfer, not before it, so a batch
            // of small files starts at once. The total appears when every size is known.
            plannedSizes = nil
            finishedBytes = 0
            let listings = DestinationListings(), written = WrittenNames(), replaced = ReplacedNames()
            let planning = Task { [items, homes, origin] () -> [Int64?] in
                var planned: [Int64?] = []
                for item in items {
                    if meter.isCancelled || Task.isCancelled { return [] }
                    planned.append(await AwayLock.$user.withValue(user) { await Transfer.plannedBytes([item], from: homes[item.id] ?? origin, meter: meter) })
                }
                return planned
            }
            let planWatcher = Task { [weak self] in
                let planned = await planning.value
                guard let self, !Task.isCancelled, planned.count == items.count, planned.allSatisfy({ $0 != nil }) else { return }
                var expected = self.finishedBytes
                for size in planned.dropFirst(self.position) {
                    guard let size, size >= 0, size <= Int64.max - expected else { return }
                    expected += size
                }
                self.plannedSizes = planned
                self.total = max(self.meter.bytes, expected)
                if planned.indices.contains(self.position), let size = planned[self.position] { self.meter.setItemEnd(self.finishedBytes + size) }
            }
            let startedAt = self.startedAt
            let thermalStart = ProcessInfo.processInfo.thermalState.rawValue
            // Build 76 (NX076-01): collects the engine, routes, retries and checks of this transfer.
            let startRoute = Self.timingRoute(origin: origin, destination: destination, link: routeLink(), move: move, meter: meter, onPC: onPC)
            NXRunFacts.shared.begin(operation, route: startRoute.transport.rawValue,
                                    peerBuild: Self.peerBuild(origin: origin, destination: destination))
            meter.setOperation(operation)
            defer { meter.setOperation(nil) }
            // B76-05: the workload the benchmark parser groups by (one file, or several files or a folder).
            NXRunFacts.shared.workload(items.count == 1 && !items[0].isFolder ? "one" : "batch", id: operation)
            rate.reset(bytes: meter.bytes, now: startedAt)
            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.showProgress()
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            let companion: Bool
            if case let .webdav(session, _) = destination { companion = session.capabilities.isCompanion } else { companion = false }
            let isOnServer: Bool
            switch destination { case .share, .sftp, .webdav: isOnServer = true; default: isOnServer = false }
            for (index, item) in items.enumerated() {
                if index > 0, batchPause == .asked { await hold(wake, finished: index) }
                if meter.isCancelled { report.cancelled = true; break }
                let before = meter.bytes
                finishedBytes = before
                position = index
                meter.setItemEnd(plannedSizes?[index].map { before + $0 })
                meter.setVerifying(false)
                showProgress()
                let more = index < items.count - 1
                let place = destination.title
                // Build 84: what the question says about an old folder, which stays on every server.
                let note = isOnServer && item.isFolder ? ReplaceWords.folderQuestion : nil
                // Built only when a question needs it, never for a transfer without clashes.
                let remaining = { items[(index + 1)...].map { ($0, homes[$0.id] ?? origin) } }
                let hooks = TransferHooks(meter: meter, resolve: { [weak self] name in
                    await self?.ask(name, place: place, more: more, companion: companion, note: note) ?? .stop
                }, resolveClash: { [weak self] question in
                    await self?.askClash(question, place: place, more: more, remaining: remaining, destination: destination) ?? .stop
                }, resolveListed: { [weak self] clash in
                    await self?.ask(clash.name, place: place, more: more, companion: false, listed: clash, note: note) ?? .stop
                }, sides: { [weak self] in self?.pendingSides = $0 }, approvedRevision: { [weak self] name in
                    self?.approvedRevision(for: name)
                }, listings: listings, written: written, replaced: { replaced.add($0, $1) })
                do {
                    // Build 86: what this copy does from outside goes by the yes that it has got itself.
                    let moved = try await AwayLock.$user.withValue(user) {
                        try await lookBefore(homes[item.id] ?? origin, move: move)
                        return try await NXDiagnostics.$operation.withValue(operation) {
                            try await Transfer.run(item, from: homes[item.id] ?? origin, to: destination, move: move, hooks: hooks)
                        }
                    }
                    // Build 83 (repair 2.4): item finished; stop wait clock during between-item preparation.
                    meter.pauseWaitClock()
                    // What this item wrote is no longer what the earlier checks saw for its name.
                    baselineMemo.written(item.id)
                    if moved { report.done += 1 }
                    else { report.skipped += 1 }
                    report.finished = index + 1
                    notifyProgress.finished = index + 1
                    // Skipped items and metadata-only moves do not contribute transferred bytes.
                    // Remove their untransferred planned bytes from the remaining work.
                    if let planned = plannedSizes?[index], let known = total {
                        let (adjusted, overflow) = (known - planned).addingReportingOverflow(meter.bytes - before)
                        total = overflow ? nil : max(meter.bytes, adjusted)
                    }
                } catch is TransferStopped {
                    if meter.isCancelled { report.cancelled = true }
                    else { report.stopped = true }
                    break
                } catch {
                    NXDiagnostics.shared.event("transfer_error", id: operation, bytes: meter.bytes, total: total ?? -1,
                                               item: index + 1, code: (error as NSError).code)
                    if error is DownloadChecksumMismatch {
                        NXDiagnostics.shared.event("checksum_mismatch", id: operation, bytes: meter.bytes, total: total ?? -1)
                        NXDiagnostics.shared.recordIncident("checksum_mismatch", id: operation)
                    } else if !meter.isCancelled && !(error is CancellationError) {
                        NXDiagnostics.shared.recordIncident("error", id: operation)
                    }
                    // What Stop broke off is no error.
                    let stopped = meter.isCancelled && !Self.isSaidAfterStop(error)
                    let words = stopped ? "" : NXProblem.text(error, doing: move ? .move : .copy, at: .of(origin, destination),
                                                              began: startedAt, id: operation)
                    if error is TransferUncertain { report.failure = words; report.uncertain = true }
                    else if Self.isSaidAfterStop(error) { report.failure = words }
                    else if meter.isCancelled || error is CancellationError { report.cancelled = true }
                    else { report.failure = words }
                    break
                }
                // A successful final item is already committed; a late Stop must not relabel it.
                if meter.isCancelled && report.finished < items.count {
                    report.cancelled = true
                    break
                }
            }
            ticker.cancel()
            planning.cancel()
            planWatcher.cancel()
            endPromptPause()
            report.replaced = replaced.all
            report.bytes = meter.transferredBytes
            report.elapsed = max(ProcessInfo.processInfo.systemUptime - startedAt - pausedDuration, 0)
            prompt = nil
            let terminal = report.cancelled || report.stopped ? "cancelled" : report.failure == nil ? "done" : "failed"
            companionProgress?.submit(name: items[min(position, items.count - 1)].name, index: position + 1, count: items.count, bytes: meter.bytes, total: total, speed: nil, state: terminal, force: true)
            NXDiagnostics.shared.event(terminal == "done" ? "done" : (terminal == "cancelled" ? "cancelled" : "failed"),
                                       id: operation, bytes: report.bytes, total: total ?? -1, item: report.done, elapsed: report.elapsed)
            if terminal == "done" {
                NXStep.ended(move ? .move : .copy, at: .of(origin, destination), count: report.done, began: startedAt, id: operation)
            }
            // Build 75 (NX075-09): the benchmark's record of this transfer.
            let marks = meter.byteTimes
            let parts = NXTransferTiming.split(start: startedAt, first: marks.first, last: marks.last,
                                               end: ProcessInfo.processInfo.systemUptime, pauses: pauses)
            let route = Self.timingRoute(origin: origin, destination: destination, link: routeLink(), move: move, meter: meter, onPC: onPC)
            let runFacts = Self.facts(NXRunFacts.shared.finish(operation), transport: route.transport)
            // Build 83 (section 4 & review repair 3, rule 6): record completed single-route Wi-Fi/USB transfers >= 32 MB and >= 2 s.
            if let target = Self.companionTarget(origin: origin, destination: destination, move: move, onPC: onPC) {
                Self.recordRouteSpeedIfEligible(
                    terminal: terminal,
                    kind: route.kind,
                    transport: route.transport,
                    runFacts: runFacts,
                    peerID: target.peerID,
                    direction: target.direction,
                    bytes: report.bytes,
                    transferMs: parts.xfer
                )
            }
            // Build 76 (NX076-01): `switches` counted the reconnect waits before; now the waits and the
            // route changes are recorded apart, with the whole route history.
            if stoppedBy == .system {
                NXDiagnostics.shared.event("background_expired", id: operation, bytes: report.bytes, total: total ?? -1)
                NXDiagnostics.shared.recordIncident("background_stopped", id: operation)
            } else if report.cancelled || report.stopped {
                NXDiagnostics.shared.recordIncident("cancelled", id: operation)
            }
            let endSnap = meter.diagnosticSnapshot()
            NXDiagnostics.shared.timing(NXTransferTiming(
                kind: route.kind, outcome: terminal == "done" ? .done : (terminal == "cancelled" ? .cancelled : .failed),
                transport: route.transport, prepMs: parts.prep, xferMs: parts.xfer, finalMs: parts.final,
                totalMs: parts.total, bytes: report.bytes, waits: marks.waits, thermalStart: thermalStart,
                thermalEnd: ProcessInfo.processInfo.thermalState.rawValue,
                maxWaitMs: endSnap.maxWaitMs, answerMs: Int64((answerTime * 1000).rounded()),
                facts: runFacts), id: operation)
            companionProgress = nil
            AwayLock.shared.uses(self, false)
            running = false
            batchPause = .none
            isHeld = false
            self.wake = nil
            timing = ""
            cableHint = ""
            cableEstimate.reset()
            cableTarget = nil
            notifications.transferEnded(Self.notificationOutcome(report, stoppedBy: stoppedBy), move: move,
                                        finished: report.finished, count: items.count, bytes: report.bytes)
            finished(report)
            if !running && !waiting.isEmpty { waiting.removeFirst().begin() }
            if !running {
                BackgroundTransfer.shared.end(success: report.failure == nil && !report.cancelled && !report.stopped)
                TransferLiveActivity.shared.end(title: items.count == 1 ? items[0].name : "\(items.count) items",
                                                outcome: TransferLiveActivity.outcome(cancelled: report.cancelled || report.stopped,
                                                                                      failed: report.failure != nil))
                let actions = idleActions
                idleActions.removeAll()
                actions.forEach { $0() }
            }
        }
    }

    /// The person has tapped Stop, and this has to be said all the same. Build 85: also when the server has refused a Replace in its last
    /// moment and the new one has got a name of its own.
    nonisolated static func isSaidAfterStop(_ error: Error) -> Bool {
        error is TransferUncertain || error is ReplaceRefused || (error as? ReplaceStopped)?.end.leavesNames == true
    }

    /// Asks iOS to let the transfer go on outside the app. Stop in the system's progress view cancels like the Cancel button.
    private func askForBackgroundTime() {
        BackgroundTransfer.shared.begin(title: title, onExpire: { [weak self] in self?.cancel(origin: .system) },
                                        onGraceEnd: { [weak self] in
            guard let self, self.running else { return }
            self.notifications.backgroundTimeEnded(finished: self.notifyProgress.finished, count: self.notifyProgress.count)
        })
    }

    // MARK: Build 79 (NX079-06): pause between items

    /// The batch stands still once the item that is running now has finished.
    func pauseAfterItem() {
        guard pauseLabel != nil else { return }
        NXDiagnostics.shared.event("batch_pause", id: diagnosticID, bytes: meter.bytes, total: total ?? -1, item: position + 1)
        batchPause = .asked
        showProgress()
    }

    /// Goes on with the next item, or takes back a pause that hasn't begun.
    func resumeBatch() {
        guard batchPause != .none else { return }
        batchPause = .none
        letGo()
    }

    private func letGo() {
        let waiting = held
        held = nil
        waiting?.resume()
    }

    /// Waits before the next item. The screen may lock and iOS isn't asked for time, so its running out can't end a
    /// batch that isn't doing anything. The time spent here counts for no speed.
    private func hold(_ wake: TransferWakeHolder, finished: Int) async {
        let since = ProcessInfo.processInfo.systemUptime
        meter.pauseWaitClock()
        batchPause = .paused
        NXDiagnostics.shared.event("batch_paused", id: diagnosticID, bytes: meter.bytes, total: total ?? -1, item: finished)
        wake.update(active: false)
        showProgress()
        BackgroundTransfer.shared.pause(title: title, subtitle: "Open NewExplorer to resume")
        await withCheckedContinuation { held = $0 }
        let until = max(ProcessInfo.processInfo.systemUptime, since)
        let time = until - since
        pauses.append(since...until)
        batchPause = .none
        NXDiagnostics.shared.event("batch_resumed", id: diagnosticID, bytes: meter.bytes, total: total ?? -1, item: finished, elapsed: time)
        guard !meter.isCancelled else { return }
        wake.update(active: true)
        askForBackgroundTime()
        rate.reset(bytes: meter.bytes, now: ProcessInfo.processInfo.systemUptime)
    }

    func cancel(origin: CancelOrigin = .user) {
        guard running else { return }
        // iOS ran out of time for something that stands still: there is nothing to stop.
        if origin == .system, batchPause == .paused || isHeld { return }
        NXDiagnostics.shared.event("cancel_requested", id: diagnosticID, bytes: meter.bytes, total: total ?? -1)
        if stoppedBy == nil { stoppedBy = origin }
        if origin == .system {
            // Build 75 (NX075-08): iOS (or the Stop button outside the app) ended the transfer.
            NXDiagnostics.shared.event("background_expired", id: diagnosticID, bytes: meter.bytes, total: total ?? -1, code: 3)
        }
        logger.notice("Cancellation requested: \(origin.rawValue, privacy: .public)")
        if origin == .system {
            // Do not immediately start more background work after the OS stopped this job.
            let pending = waiting
            waiting.removeAll()
            for job in pending { job.removed() }
        }
        meter.cancel()
        activeTask?.cancel()
        choose(.stop, forAll: false)
        letGo()
    }

    func choose(_ choice: ConflictChoice, forAll: Bool) {
        if forAll {
            always = choice
            // Replace all covers only the files recorded before this question, at those revisions.
            replaceAllBaseline = choice == .replace ? pendingBaseline : nil
            replaceAllList = choice == .replace ? pendingList : nil
        }
        pendingBaseline = nil
        pendingList = nil
        // Build 86: without this record the time of the answer looks like a slow start of the copy.
        if answer != nil, let since = promptStartedAt {
            let time = max(ProcessInfo.processInfo.systemUptime - since, 0)
            answerTime += time
            NXDiagnostics.shared.event("question_answered", id: diagnosticID, bytes: meter.bytes, total: total ?? -1, item: position + 1, elapsed: time)
        }
        endPromptPause()
        meter.pauseWaitClock()
        prompt = nil
        rate.reset(bytes: meter.bytes, now: ProcessInfo.processInfo.systemUptime)
        let waiting = answer
        answer = nil
        waiting?.resume(returning: choice)
    }

    private func endPromptPause() {
        if let pausedAt = promptStartedAt {
            pauses.append(pausedAt...max(ProcessInfo.processInfo.systemUptime, pausedAt))
            promptStartedAt = nil
        }
    }

    #if DEBUG
    // Time to open a page before the question comes: UITests/QuestionTouchTests.swift. 8 seconds, or more when it says so.
    private static func timeToOpenAPage() async {
        guard let slow = ProcessInfo.processInfo.environment["NX_SLOW_WORK"] else { return }
        try? await Task.sleep(nanoseconds: max(UInt64(slow) ?? 0, 8) * 1_000_000_000)
    }
    #endif

    private func ask(_ name: String, place: String, more: Bool, companion: Bool, listed: ListedClash? = nil,
                     note: ((String) -> String)? = nil) async -> ConflictChoice {
        if let always {
            // On a PC running NewExplorer, Replace all never answers a folder or a move within the PC, whichever
            // question it was chosen on: each of these is replaced only after its own Replace.
            // Build 84: on a network drive it answers for what was there at the tap and is completely the same.
            let isCovered = listed.map { now in replaceAllList.map(now.isCovered) == true } ?? !(companion || replaceAllBaseline != nil)
            if always != .replace || isCovered { return always }
        }
        #if DEBUG
        await Self.timeToOpenAPage()
        #endif
        if meter.isCancelled { return .stop }
        pendingBaseline = nil
        pendingList = listed
        return await withCheckedContinuation { continuation in
            answer = continuation
            meter.pauseWaitClock()
            promptStartedAt = ProcessInfo.processInfo.systemUptime
            promptTitle = ConflictQuestion.title
            prompt = Prompt(name: name, place: place, more: more, note: note?(name), canReplaceAll: !companion, sides: pendingSides)
        }
    }

    // A file clash on a PC running NewExplorer. Replace all never answers it: a file it approved is
    // replaced by Transfer at the recorded revision without asking, and anything else is asked again.
    private func askClash(_ question: ClashQuestion, place: String, more: Bool,
                          remaining: () -> [(Entry, Location)], destination: Location) async -> ConflictChoice {
        if let always, always != .replace { return always }
        #if DEBUG
        await Self.timeToOpenAPage()
        #endif
        if meter.isCancelled { return .stop }
        pendingBaseline = nil
        pendingList = nil
        if more && question.replaceUnavailable == nil {
            var memo = baselineMemo
            var baseline = await Transfer.replaceBaseline(remaining(), to: destination, meter: meter, memo: &memo, excluding: question.name)
            // The file this question is about may be written next, so later questions don't reuse its check.
            memo.touched(question.name)
            baselineMemo = memo
            if meter.isCancelled { return .stop }
            // This file is written first, so a later item with the same final name can't be approved now.
            if baseline?[question.name] != nil { baseline?[question.name] = .unverifiable }
            pendingBaseline = baseline
        }
        if meter.isCancelled { return .stop }
        return await withCheckedContinuation { continuation in
            answer = continuation
            meter.pauseWaitClock()
            promptStartedAt = ProcessInfo.processInfo.systemUptime
            promptTitle = ConflictQuestion.title
            prompt = Prompt(name: question.name, place: place, more: more,
                            canReplace: question.replaceUnavailable == nil, note: question.replaceUnavailable, sides: pendingSides)
        }
    }

    // MARK: Build 86: a copy that began at home

    /// The router has found that nothing at home answers. Then the copy stands still like a paused batch: the screen may lock, iOS isn't
    /// asked for time, and the time counts for no speed. The question goes away by itself when the PC answers at home again.
    private func lookOutside() {
        guard let away = meter.away else { return }
        let holds = away.isWaiting && !meter.isCancelled
        if holds != isHeld {
            isHeld = holds
            let now = ProcessInfo.processInfo.systemUptime
            NXDiagnostics.shared.event(holds ? "away_waits" : "away_wait_over", id: diagnosticID, bytes: meter.bytes, total: total ?? -1, item: position + 1)
            meter.pauseWaitClock()
            rate.reset(bytes: meter.bytes, now: now)
            wake?.update(active: !holds)
            if holds {
                promptStartedAt = now
                BackgroundTransfer.shared.pause(title: title, subtitle: "Open NewExplorer to go on")
            } else {
                endPromptPause()
                if !meter.isCancelled { askForBackgroundTime() }
            }
        }
        if holds, away.isAsking, prompt == nil {
            let left = total.map { max(0, $0 - meter.bytes) }.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            promptTitle = AwayWords.title
            prompt = Prompt(name: "", place: "", more: false, away: AwayWords.question(left: left))
        } else if prompt?.away != nil, !holds || !away.isAsking {
            prompt = nil
        }
    }

    /// The answer, or "Go on now" later in the bar. A question that was closed without one means waiting.
    func goOnFromOutside(_ goOn: Bool) {
        guard isHeld else { return }
        // Until Face ID has said yes, the copy waits.
        meter.away?.answer(goOn: false)
        if prompt?.away != nil { prompt = nil }
        showProgress()
        guard goOn, let away = meter.away else { return }
        Task {
            guard (try? await AwayLock.shared.open(byHand: true)) != nil, running, meter.away === away else { return }
            AwayLock.shared.uses(self, true)
            away.answer(goOn: true)
            showProgress()
        }
    }

    /// Build 86: before each item of a copy. From outside Face ID has to have said yes, and then the copy may end behind. Nothing is moved
    /// away from the PC there, and that is said before anything is copied.
    private func lookBefore(_ origin: Location, move: Bool) async throws {
        guard activeRoutesProvider().contains(.away) else { return }
        if move, case let .webdav(session, _) = origin, session.activeLink == .away, let no = session.rules.whyNot(.all) { throw ExplorerError(no, why: .refused) }
        try await AwayLock.shared.open(byHand: true)
        AwayLock.shared.uses(self, true)
    }

    private func approvedRevision(for name: String) -> String? {
        guard always == .replace, case let .file(revision)? = replaceAllBaseline?[name] else { return nil }
        return revision
    }

    private func showProgress() {
        guard running, !items.isEmpty else { return }
        lookOutside()
        let name = items[min(position, items.count - 1)].name
        title = items.count == 1 ? "\(verb) \(name)" : "\(verb) \(position + 1) of \(items.count) · \(name)"
        let bytes = meter.bytes
        let now = ProcessInfo.processInfo.systemUptime
        // Nothing changes while the batch is paused, and an hour of it would push older records out.
        if batchPause != .paused, !isHeld {
            let snap = meter.diagnosticSnapshot(now: now)
            NXDiagnostics.shared.recordTick(id: diagnosticID, bytes: bytes, handedBytes: snap.handedBytes,
                                            inFlight: snap.inFlight, oldestMs: snap.oldestMs,
                                            pieceBytes: snap.pieceBytes, connections: snap.connections)
            if prompt == nil, !meter.isVerifying, snap.currentWaitMs >= 10_000 {
                NXDiagnostics.shared.recordIncident("stall_10s", id: diagnosticID)
            }
            if now - lastSample >= 5 {
                lastSample = now
                if prompt != nil {
                    NXDiagnostics.shared.event("conflict", id: diagnosticID, bytes: bytes, total: total ?? -1, item: position + 1)
                } else {
                    NXDiagnostics.shared.progress(id: diagnosticID, bytes: bytes, total: total ?? -1, item: position + 1,
                                                  handedBytes: snap.handedBytes, inFlight: snap.inFlight,
                                                  oldestMs: snap.oldestMs, timeoutMs: snap.timeoutMs,
                                                  pieceBytes: snap.pieceBytes, connections: snap.connections)
                }
            }
        }
        if isHeld {
            title = AwayWords.paused(finished: position, of: items.count, name: name)
            timing = prompt != nil ? "Waiting for your choice" : AwayWords.waits
            rate.reset(bytes: bytes, now: now)
            cableEstimate.reset()
            cableHint = ""
        } else if prompt != nil {
            rate.reset(bytes: bytes, now: now)
            timing = "Waiting for your choice"
            cableEstimate.reset()
            cableHint = ""
        } else if meter.isCancelled {
            timing = "Cancelling…"
            cableEstimate.reset()
            cableHint = ""
        } else if batchPause == .paused {
            title = "Paused · \(position + 1) of \(items.count) finished"
            let behind = waiting.isEmpty ? "" : " \(waiting.count) more \(waiting.count == 1 ? "transfer waits" : "transfers wait") behind it."
            timing = "Closing NewExplorer ends it." + behind
            rate.reset(bytes: bytes, now: now)
            cableEstimate.reset()
            cableHint = ""
        } else {
            // Build 75 (NX075-08): Preparing…, what the copy runs through, Reconnecting… or Verifying….
            let next = TransferPhase.of(bytes: bytes, sent: meter.byteTimes.first != nil, reconnecting: meter.isReconnecting,
                                        verifying: meter.isVerifying, link: way())
            phase = Self.advance(from: phase, to: next, rate: &rate, bytes: bytes, now: now)
            if case let .transferring(activeWay) = phase {
                timing = phase.text + " · " + Self.speedLine(rate: &rate, bytes: bytes, total: total, now: now)
                let missing = total.map { max(0, $0 - bytes) }
                let cableSpeed = cableTarget.flatMap { NXRouteSpeeds.shared.cableSpeed(peerID: $0.peerID, direction: $0.direction) }
                cableHint = cableEstimate.update(way: activeWay, missingBytes: missing,
                                                 currentSpeed: rate.bytesPerSecond,
                                                 measuredSeconds: rate.measuredDuration(now: now),
                                                 cableSpeed: cableSpeed) ?? ""
            } else {
                // Build 75 (NX075-05): the cable or Wi-Fi went away; Cancel still works while it waits.
                if phase == .reconnecting { rate.reset(bytes: bytes, now: now) }
                timing = phase.text
                cableEstimate.reset()
                cableHint = ""
            }
            if batchPause == .asked {
                timing = (items[min(position, items.count - 1)].isFolder ? "Pausing after this folder" : "Pausing after this item") + " · " + timing
            }
        }
        // iOS asks about notifications once. Not over the app's own question, and the time spent choosing doesn't count.
        let worked = now - startedAt - pausedDuration
        if running, prompt == nil, worked > TransferNotifications.askAfter {
            notifications.transferRunning(for: worked)
        }
        let size = { (value: Int64) in ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
        if let total, total > 0 {
            let part = min(Double(bytes) / Double(total), 1)
            fraction = part
            detail = "\(size(min(bytes, total))) of \(size(total)) · \(Int(part * 100))%"
        } else {
            fraction = items.count > 1 ? Double(position) / Double(items.count) : nil
            detail = bytes > 0 ? size(bytes) : ""
        }
        companionProgress?.submit(name: name, index: position + 1, count: items.count, bytes: bytes, total: total, speed: rate.bytesPerSecond, state: prompt != nil || batchPause == .paused || isHeld ? "paused" : "copying")
        BackgroundTransfer.shared.update(title: title, subtitle: [detail, timing].filter { !$0.isEmpty }.joined(separator: " · "),
                                         fraction: fraction)
        TransferLiveActivity.shared.update(title: title, detail: detail, timing: timing, fraction: fraction)
    }

    /// Build 75 (NX075-08): leaving Preparing… or Reconnecting… starts the speed afresh, so the time left
    /// isn't pulled down by the wait.
    static func advance(from old: TransferPhase, to new: TransferPhase, rate: inout TransferRate,
                        bytes: Int64, now: TimeInterval) -> TransferPhase {
        if old.restartsRate, case .transferring = new { rate.reset(bytes: bytes, now: now) }
        return new
    }

    /// The speed and the time left while bytes flow.
    static func speedLine(rate: inout TransferRate, bytes: Int64, total: Int64?, now: TimeInterval) -> String {
        rate.observe(bytes: bytes, now: now)
        if let total, total > 0, bytes >= total { return "Finishing…" }
        if rate.stalled { return "Waiting for data…" }
        guard let speed = rate.bytesPerSecond else { return "Measuring speed…" }
        var line = TransferRate.speedText(speed)
        if let eta = rate.remaining(bytes: bytes, total: total) {
            line += " · " + TransferRate.etaText(eta) + " remaining"
        }
        return line
    }

    /// Build 75 (NX075-09): the direction and route for the `transfer_timing` record. A remote destination
    /// counts as `to_pc`, a remote source as `to_iphone`; a Companion route is the cable or Wi-Fi at the end.
    /// Build 83 (section 4): Companion peer id and direction for a transfer between iPhone and PC (nil for on_pc).
    nonisolated static func companionTarget(origin: Location, destination: Location, move: Bool, onPC: Bool? = nil)
        -> (peerID: String, direction: NXRouteSpeeds.Direction)? {
        if onPC ?? staysOnPC(origin: origin, destination: destination, move: move) { return nil }
        if case let .webdav(session, _) = destination, session.capabilities.isCompanion,
           let peerID = session.capabilities.peerID {
            return (peerID, .toPC)
        }
        if case let .webdav(session, _) = origin, session.capabilities.isCompanion,
           let peerID = session.capabilities.peerID {
            return (peerID, .toIPhone)
        }
        return nil
    }

    /// Build 83 (section 2): true when the work stays on the PC: a copy between two folders on the same Companion supporting `copy-v1`.
    /// Build 84: and a move, which is a rename there, also with an older Companion.
    nonisolated static func staysOnPC(origin: Location, destination: Location, move: Bool) -> Bool {
        guard case let .webdav(src, _) = origin, case let .webdav(dst, _) = destination else { return false }
        return src.sameServer(as: dst) && Self.worksInside(dst, move: move)
    }
    private nonisolated static func worksInside(_ pc: WebDAVSession, move: Bool) -> Bool {
        pc.capabilities.isCompanion && (move || pc.capabilities.supportsServerCopy)
    }
    /// Build 84: also over two different ways to the same PC. For that the app has to look at its trusted PCs.
    nonisolated static func staysOnPCOverAnyWay(origin: Location, destination: Location, move: Bool) async -> Bool {
        guard case let .webdav(src, _) = origin, case let .webdav(dst, _) = destination, worksInside(dst, move: move) else { return false }
        return await src.samePC(as: dst)
    }

    nonisolated static func timingRoute(origin: Location, destination: Location, link: CompanionLink?,
                                        move: Bool = false, meter: TransferMeter? = nil, onPC: Bool? = nil)
        -> (kind: NXTransferTiming.Kind, transport: NXTransferTiming.Transport) {
        if onPC ?? staysOnPC(origin: origin, destination: destination, move: move), (meter?.ranOnPCOnly ?? true) {
            return (.onPC, .local)
        }
        func transport(_ place: Location) -> NXTransferTiming.Transport? {
            if case let .webdav(session, _) = place, session.capabilities.isCompanion {
                switch link {
                case .usb: return .usb
                case .wifi: return .wifi
                case .away: return .away
                case nil: return ConnectionIndicator.route(for: place) == .usb ? .usb : .wifi
                }
            }
            switch ConnectionIndicator.route(for: place) {
            case .smb: return .smb
            case .sftp: return .sftp
            case .usb: return .usb
            case .companionWiFi: return .wifi
            case .away: return .away
            case nil:
                if case .webdav = place { return .wifi }
                return nil
            }
        }
        if let route = transport(destination) { return (.toPC, route) }
        if let route = transport(origin) { return (.toIPhone, route) }
        return (.local, .local)
    }

    /// Build 76 (NX076-01): a transfer that never reached the PC's own engines (SMB, SFTP or a copy on
    /// the iPhone) is named after its route.
    nonisolated static func facts(_ facts: NXRunFacts.Facts, transport: NXTransferTiming.Transport) -> NXRunFacts.Facts {
        var facts = facts
        if facts.engines.isEmpty, [.smb, .sftp, .local].contains(transport) { facts.engines = [transport.rawValue] }
        return facts
    }

    /// Build 76 (NX076-01): the Companion's build number (the end of its version), when one end is a Companion.
    nonisolated static func peerBuild(origin: Location, destination: Location) -> Int? {
        for place in [destination, origin] {
            if case let .webdav(session, _) = place, session.capabilities.isCompanion,
               let version = session.capabilities.companionVersion,
               let last = version.split(separator: ".").last, last.count <= 6 {
                return Int(last)
            }
        }
        return nil
    }

    /// Build 83 (section 4 & review repair 3, rule 6): records a completed single-route Wi-Fi/USB transfer's
    /// speed for the cable estimate, ignoring transfers that changed route after the first byte.
    nonisolated static func recordRouteSpeedIfEligible(terminal: String,
                                           kind: NXTransferTiming.Kind,
                                           transport: NXTransferTiming.Transport,
                                           runFacts: NXRunFacts.Facts,
                                           peerID: String,
                                           direction: NXRouteSpeeds.Direction,
                                           bytes: Int64,
                                           transferMs: Int64,
                                           store: NXRouteSpeeds = .shared) {
        guard terminal == "done",
              kind == .toPC || kind == .toIPhone,
              runFacts.routeChanges == 0,
              transport == .usb || transport == .wifi else { return }
        store.record(
            peerID: peerID,
            route: transport == .usb ? .usb : .wifi,
            direction: direction,
            bytes: bytes,
            seconds: Double(transferMs) / 1000.0
        )
    }

    /// The route of a transfer with a Companion PC at one end: the cable or Wi-Fi, as it is now.
    static func routeLink(origin: Location, destination: Location) -> @MainActor () -> CompanionLink? {
        for place in [destination, origin] {
            if case let .webdav(session, _) = place, session.capabilities.isCompanion {
                return { [weak session] in session?.activeLink }
            }
        }
        return { nil }
    }

    /// Build 83 (section 4, rule 3): live connection routes for both origin and destination of a running copy.
    /// Reads only what is already open (`activeLink`), so a copy from SMB to PC over cable marks both.
    static func activeRoutes(origin: Location, destination: Location) -> @MainActor () -> [ConnectionRoute] {
        var staticRoutes: [ConnectionRoute] = []
        var sessions: [WebDAVSession] = []
        for place in [origin, destination] {
            switch place {
            case .share:
                if !staticRoutes.contains(.smb) { staticRoutes.append(.smb) }
            case .sftp:
                if !staticRoutes.contains(.sftp) { staticRoutes.append(.sftp) }
            case let .webdav(session, _):
                if session.capabilities.isCompanion, !sessions.contains(where: { $0 === session }) {
                    sessions.append(session)
                }
            default:
                break
            }
        }
        return { [sessions] in
            var out = staticRoutes
            for s in sessions {
                let r = ConnectionIndicator.route(companionLink: s.activeLink)
                if !out.contains(r) { out.append(r) }
            }
            return out.sorted()
        }
    }

    /// Build 83 (NX083-02): what a copy runs through, for the bar. The destination counts first, then the source. A Companion's
    /// link is asked each time, so the words follow a copy that moves between the cable and Wi-Fi.
    static func way(origin: Location, destination: Location, move: Bool = false, meter: TransferMeter? = nil) -> @MainActor () -> TransferWay? {
        let onPC = staysOnPC(origin: origin, destination: destination, move: move)
        for place in [destination, origin] {
            switch place {
            case let .webdav(session, _):
                guard session.capabilities.isCompanion else { return { .webdav } }
                return { [weak session, weak meter] in
                    if let meter {
                        if meter.isOnPC { return .onPC }
                    } else if onPC {
                        return .onPC
                    }
                    return session.map { TransferWay($0.activeLink) }
                }
            case .share: return { .smb }
            case .sftp: return { .sftp }
            default: continue
            }
        }
        return { nil }
    }

    /// Build 75 (NX075-08): how a finished transfer is told outside the app.
    static func notificationOutcome(_ report: Report, stoppedBy: CancelOrigin?) -> TransferNotificationOutcome {
        if report.cancelled || report.stopped { return stoppedBy == .system ? .backgroundStopped : .cancelled }
        if report.uncertain { return .uncertain }
        if report.failure != nil { return .failed }
        return .done
    }
}

// The bar under the panes while a transfer runs.
struct TransferBar: View {
    @ObservedObject var center: TransferCenter
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(center.title).lineLimit(1).truncationMode(.middle)
                Spacer()
                if !center.waiting.isEmpty {
                    Menu("Queued (\(center.waiting.count))") {
                        ForEach(center.waiting) { job in
                            Button("Remove " + job.title, role: .destructive) { center.removeWaiting(job.id) }
                        }
                    }
                }
                Button(role: .destructive) { center.cancel() } label: { Text("Cancel").redWord() }.accessibilityIdentifier("transfer-cancel")
            }
            if let fraction = center.fraction {
                ProgressView(value: fraction).animation(.linear(duration: 0.25), value: fraction)
            } else { ProgressView().progressViewStyle(.linear) }
            if !center.detail.isEmpty { Text(center.detail).foregroundStyle(.secondary).monospacedDigit() }
            HStack(alignment: .firstTextBaseline) {
                if !center.timing.isEmpty {
                    Text(center.timing).foregroundStyle(.secondary).monospacedDigit()
                        .accessibilityIdentifier("transfer-timing")
                }
                Spacer(minLength: 8)
                if let label = center.pauseLabel {
                    Button(label) { center.pauseAfterItem() }.accessibilityIdentifier("transfer-pause")
                } else if center.batchPause == .asked {
                    Button("Don’t pause") { center.resumeBatch() }.accessibilityIdentifier("transfer-keep-going")
                } else if center.batchPause == .paused {
                    Button("Resume") { center.resumeBatch() }.fontWeight(.semibold).accessibilityIdentifier("transfer-resume")
                } else if center.isHeld, center.prompt == nil, center.canGoOnNow {
                    Button(AwayWords.goOnNow) { center.goOnFromOutside(true) }.accessibilityIdentifier("transfer-go-on")
                }
            }
            if !center.cableHint.isEmpty {
                Text(center.cableHint)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("transfer-cable-hint")
            }
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .seaglassSurface()
        .conflictQuestion(center)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer-bar")
    }
}

// Asks once per name that already exists; with "Do this for all" a choice answers the rest of the transfer.
// Build 81: it belongs to the bar of its transfer, because since iOS 26 a question points to the view it belongs to. While a
// viewer is open, only the viewer's own bar asks: the main screen can't show a question under it.
// A page that lies over the bar (Settings, the page of a PC, Info, a share sheet …) stays open. The transfer waits, and the
// question comes when the page is closed. The same goes for a menu, another question, and an app that isn't in front. Only a
// question that was on the screen counts as Stop when it is closed. A question that goes away together with its viewer isn't
// Stop: the main screen asks it again.
// Build 87: it is a small page now (NameQuestion, opened by NamePage), because a question of iOS can't hold a switch. The one of Build 86,
// whether a copy goes on from outside, is a question of iOS as before.
struct ConflictQuestion: ViewModifier {
    static let title = "Name already exists", keepBoth = "Keep both"
    @ObservedObject var center: TransferCenter
    let inViewer: Bool
    /// The viewer of this bar is closing. Its bar asks nothing any more.
    @Binding var leaving: Bool
    @State private var place = QuestionPlace()
    /// The page with "Name already exists".
    @State private var names = NamePage()
    /// The question about outside that iOS shows now or is asked to show.
    @State private var open: UUID?
    /// That question really was on the screen.
    @State private var seen = false
    private var isItsTurn: Bool { inViewer == (center.viewers > 0) }
    private var askingAboutOutside: Binding<Bool> {
        Binding(get: { center.asking && open != nil && open == center.prompt?.id && center.prompt?.away != nil && isItsTurn },
                set: { shown in
                    guard !shown, let id = open, id == center.prompt?.id else { return }
                    open = nil
                    // It went away together with its viewer. The main screen asks when the viewer is gone.
                    if inViewer && (leaving || place.isClosing) { return }
                    // Without a choice only the person can stop the transfer. Otherwise it is asked again.
                    let wasSeen = seen || (isItsTurn && place.over == .question)
                    if QuestionTurn.stops(seen: wasSeen, active: QuestionPlace.isAppActive) { center.asking = false }
                })
    }
    /// Asks as soon as nothing lies over the bar, and looks after the question until it is answered.
    @MainActor private func askUntilAnswered() async {
        guard let prompt = center.prompt else { return }
        let id = prompt.id, isName = prompt.away == nil
        var turn = QuestionTurn()
        while !Task.isCancelled, center.prompt?.id == id, center.asking {
            // A question that is open when the viewer begins to close goes away with it.
            let step = leaving ? .wait : turn.next(open: isName ? names.isOpen(id) : open == id, over: place.over, isItsTurn: isItsTurn,
                                                   active: QuestionPlace.isAppActive)
            switch step {
            case .wait: break
            case .ask where isName: if let below = place.page { names.open(prompt, of: center, over: below) }
            case .ask: seen = false; open = id
            case .seen: if !seen { seen = true }
            case .askAgain: open = nil; names.close(id)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // Answered, or this bar has gone.
        names.close(id)
    }
    func body(content: Content) -> some View {
        content
        .background { QuestionPlace.Marker(place: place).accessibilityHidden(true).allowsHitTesting(false) }
        .task(id: center.prompt?.id) { await askUntilAnswered() }
        // The viewer closes as if no question lay over it, and the main screen asks then.
        .onChange(of: leaving) { _, leaving in if leaving { names.close(nil, animated: false) } }
        .accentOnEveryPage()
        .confirmationDialog(
            center.promptTitle,
            isPresented: askingAboutOutside,
            titleVisibility: .visible, presenting: center.prompt
        ) { _ in
            Button(AwayWords.goOn) { center.goOnFromOutside(true) }
            Button(AwayWords.wait) { center.goOnFromOutside(false) }
        } message: { prompt in
            Text(prompt.away ?? "")
        }
        .questionWords()
    }
}

/// Opens and closes the page "Name already exists". UIKit does it, as for the sheets in the viewer, and not a `.sheet` of SwiftUI: when another page
/// or an alert opened in the same moment, that one didn't come any more, however often it was asked for (seen on an iPhone, not why). With UIKit it
/// can be seen whether the page is there, and a try that came to nothing leaves nothing behind.
@MainActor final class NamePage: NSObject, UISheetPresentationControllerDelegate {
    private var page: UIViewController?
    /// The question that it is about, and when it was opened.
    private var id: UUID?, since: TimeInterval = 0
    private var height: CGFloat = 400
    private var closedByHand: () -> Void = {}

    /// The page with this question lies over the bar, or is just opening or closing there.
    func isOpen(_ id: UUID) -> Bool { id == self.id && page?.presentingViewController != nil }

    /// Nothing happens while something else is there. UIKit may need a moment, so the next try comes half a second later at the earliest.
    func open(_ prompt: TransferCenter.Prompt, of center: TransferCenter, over below: UIViewController) {
        let now = ProcessInfo.processInfo.systemUptime
        guard below.presentedViewController == nil, page == nil || now - since >= 0.5 else { return }
        let question = NameQuestion(prompt: prompt, answer: { [weak self, weak center] choice, forAll in
            // A second tap while the page closes doesn't answer the next question.
            guard let center, center.prompt?.id == prompt.id else { return }
            center.choose(choice, forAll: forAll)
            self?.close(prompt.id)
        }, isHigh: { [weak self] in self?.fits($0) })
        let page = UIHostingController(rootView: question.solidInTheDark().accentOnEveryPage())
        page.modalPresentationStyle = .pageSheet
        if let sheet = page.sheetPresentationController {
            sheet.detents = [.custom { [weak self] _ in self?.height }]
            sheet.prefersGrabberVisible = true
            sheet.delegate = self
        }
        // Pulled down, or a tap beside it. Only the person can do that, so it is Stop. When the app closes the page, this isn't called.
        closedByHand = { [weak center] in if let center, center.prompt?.id == prompt.id { center.asking = false } }
        (self.page, id, since) = (page, prompt.id, now)
        below.present(page, animated: true)
    }
    private func fits(_ height: CGFloat) {
        guard height > 0, height != self.height else { return }
        self.height = height
        guard let sheet = page?.sheetPresentationController else { return }
        sheet.animateChanges { sheet.invalidateDetents() }
    }
    /// Only this question: the next one may be open already. Nil: any. When the page under it is just closing, it goes with that one.
    func close(_ id: UUID?, animated: Bool = true) {
        guard let page, id == nil || id == self.id else { return }
        if let below = page.presentingViewController, !page.isBeingDismissed, !below.isBeingDismissed { below.dismiss(animated: animated) }
        (self.page, self.id) = (nil, nil)
    }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard presentationController.presentedViewController === page else { return }
        (page, id) = (nil, nil)
        closedByHand()
    }
}

/// Build 87: the question "Name already exists": size and date of both, the choices, one switch for all that come after, and Stop.
/// The switch is off each time it asks. To pull the page down, or a tap beside it, is Stop, as before.
struct NameQuestion: View {
    let prompt: TransferCenter.Prompt
    let answer: (ConflictChoice, Bool) -> Void
    /// The page is as high as its words.
    var isHigh: (CGFloat) -> Void = { _ in }
    @State private var forAll = false

    static func words(_ prompt: TransferCenter.Prompt) -> String {
        "“\(prompt.name)” already exists in \(prompt.place). \(prompt.note ?? "Replace overwrites it.") Keep both adds a number to the new copy."
    }
    static let oneAtATime = "Replace can only be chosen one at a time here."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(ConflictQuestion.title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Text(Self.words(prompt)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let sides = prompt.sides {
                    VStack(alignment: .leading, spacing: 6) {
                        side("New", sides.new, "name-new")
                        side("There", sides.there, "name-there")
                    }
                }
                if prompt.more {
                    Toggle("Do this for all", isOn: $forAll).accessibilityIdentifier("name-for-all")
                    if forAll && prompt.canReplace && !prompt.canReplaceAll {
                        Text(Self.oneAtATime).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { choices }
                    VStack(spacing: 10) { choices }
                }
                choice("Stop") { answer(.stop, false) }
            }
            .padding(20)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { isHigh($0) }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background { QuestionPlace.Own().accessibilityHidden(true).allowsHitTesting(false) }
    }

    @ViewBuilder private var choices: some View {
        choice(ConflictQuestion.keepBoth) { answer(.keepBoth, forAll) }
        choice("Skip") { answer(.skip, forAll) }
        if prompt.canReplace { choice("Replace") { answer(.replace, forAll) }.disabled(!prompt.replaces(forAll: forAll)) }
    }
    private func choice(_ title: String, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) { Text(title).lineLimit(1).fixedSize().frame(maxWidth: .infinity) }
            .buttonStyle(.bordered)
            .controlSize(.large)
    }
    private func side(_ title: String, _ side: NameSides.Side, _ id: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).foregroundStyle(.secondary).frame(minWidth: 48, alignment: .leading)
            Text(side.text).monospacedDigit()
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }
}

/// What the bar does with "Name already exists". It looks every 0.1 seconds until the question is answered.
struct QuestionTurn {
    enum Step { case wait, ask, seen, askAgain }
    /// So often the same question is asked again when something lies there that the bar doesn't recognise. Then that stays open and counts as seen.
    /// Otherwise an iOS that shows it in an unknown form would see it close and open without end.
    static let limit = 3
    /// So many looks nothing may be over the bar before it is asked again. Later more: if iOS shows it where the bar can't see it, there is time to
    /// answer. But it is asked again without end, because a copy never waits without a question.
    static let missingAtFirst = 10, missingLater = 50
    /// How often in a row nothing was over the bar although the question should be there.
    private var missing = 0
    /// How often the question was asked again since it was recognised.
    private var again = 0

    mutating func next(open: Bool, over: QuestionPlace.Over, isItsTurn: Bool, active: Bool) -> Step {
        guard active else { missing = 0; return .wait }
        missing = open && over == .nothing ? missing + 1 : 0
        guard open else { return over == .nothing && isItsTurn ? .ask : .wait }
        // The other bar asks now. What lies over this one isn't its own question.
        guard isItsTurn else { return .askAgain }
        switch over {
        case .question:
            again = 0
            return .seen
        // Build 87: a page that is just opening. In a moment it says whether it is the question.
        case .opening: return .wait
        // iOS may need a moment to show it, but not a second. It didn't come, so nobody has seen it.
        case .nothing:
            guard missing >= (again < Self.limit ? Self.missingAtFirst : Self.missingLater) else { return .wait }
            again += 1
            missing = 0
            return .askAgain
        // Something else came first, so iOS didn't show the question.
        case .other:
            guard again < Self.limit else { return .seen }
            again += 1
            return .askAgain
        }
    }
    /// The question was closed without a choice: that is Stop only if it was on the screen and the app is active.
    static func stops(seen: Bool, active: Bool) -> Bool { seen && active }
}

/// What lies over the view that asks "Name already exists".
@MainActor final class QuestionPlace {
    enum Over {
        /// Nothing, and the view's own page isn't just opening or closing.
        case nothing
        /// The view's own question, also with something else on top of it.
        case question
        /// Only something else: a page, a menu or another question.
        case other
        /// A page that is just opening and hasn't said yet what it is.
        case opening
    }
    private weak var view: UIView?
    static var isAppActive: Bool { UIApplication.shared.applicationState == .active }

    /// The pages that lie over each other, and which one the view is on.
    private var place: (pages: [UIViewController], own: Int)? {
        guard let view, let root = view.window?.rootViewController else { return nil }
        var pages = [root]
        while let next = pages[pages.count - 1].presentedViewController { pages.append(next) }
        guard let own = pages.lastIndex(where: { page in page.viewIfLoaded.map { view.isDescendant(of: $0) } ?? false }) else { return nil }
        return (pages, own)
    }
    /// The page with the view. A question opens over this one.
    var page: UIViewController? { place.map { $0.pages[$0.own] } }
    /// The page with the view is just closing, or it is gone.
    var isClosing: Bool {
        guard let (pages, own) = place else { return true }
        return pages[...own].contains { $0.isBeingDismissed }
    }
    var over: Over {
        guard let (pages, own) = place else { return .other }
        let above = pages[(own + 1)...]
        if above.contains(where: { Self.isTheQuestion($0) }) { return .question }
        if let last = above.last, last.isBeingPresented, !(last is UIAlertController) { return .opening }
        return above.isEmpty && !pages[own].isBeingPresented && !pages[own].isBeingDismissed ? .nothing : .other
    }
    /// Another page lies over the view and isn't just closing. Questions don't count.
    var isUnderPage: Bool {
        guard let (pages, own) = place else { return false }
        return pages[(own + 1)...].contains { !($0 is UIAlertController) && !Self.isTheQuestion($0) && !$0.isBeingDismissed }
    }
    /// The page with "Name already exists" is known by the sign that lies in it (Own), the question about outside by its words. No other
    /// question of the app has them.
    static func isTheQuestion(_ page: UIViewController) -> Bool {
        if let page = page as? UIAlertController {
            return page.title == AwayWords.title || page.actions.contains { $0.title == AwayWords.wait }
        }
        guard let view = page.viewIfLoaded else { return false }
        return signs.allObjects.contains { $0.isDescendant(of: view) }
    }
    private static let signs = NSHashTable<UIView>.weakObjects()

    /// Build 87: lies in the page "Name already exists" and tells it from every other page.
    struct Own: UIViewRepresentable {
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            QuestionPlace.signs.add(view)
            return view
        }
        func updateUIView(_ view: UIView, context: Context) {}
    }

    /// Lies behind the view and says where it is.
    struct Marker: UIViewRepresentable {
        let place: QuestionPlace
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            place.view = view
            return view
        }
        func updateUIView(_ view: UIView, context: Context) { place.view = view }
    }
}

extension View {
    func conflictQuestion(_ center: TransferCenter, inViewer: Bool = false, leaving: Binding<Bool> = .constant(false)) -> some View {
        modifier(ConflictQuestion(center: center, inViewer: inViewer, leaving: leaving))
    }
}

#if DEBUG
extension TransferCenter {
    /// For the pictures of every screen: the bar of a transfer with a queue that stands still.
    func showForScreens() {
        let names = [DebugScreens.longName, "Drawings", "Photo 1.jpg", "Photo 2.jpg", "Notes.txt"]
        items = names.map { Entry(id: $0, name: $0, isFolder: false, bytes: 780_000_000, date: nil) }
        position = 0
        running = true
        title = "Copying 1 of 5 · " + names[0]
        fraction = 0.46
        detail = "1.8 GB of 3.9 GB · 46%"
        timing = TransferPhase.transferring(.usb).text + " · 48.2 MB/s · 44 s remaining"
        waiting = ["Copy Photo 7.jpg → Tab 2", "Move Drawings → On My iPhone"].map { Waiting(title: $0, begin: {}, removed: {}) }
    }
}
#endif

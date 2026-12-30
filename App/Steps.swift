import Foundation

/// Build 85: what was done, one line for each step in its order, so that a report says what came before a problem, also after a crash.
/// What takes longer than its limit counts as slow, and a screen that doesn't answer leaves a line of its own. Never a name, only what
/// was done, on what kind of place, how many entries, how long, and the viewer's word for the kind of file.
enum NXStep {
    static let folderLimit = 1.0, fileLimit = 2.0

    static func limit(_ doing: NXDoing) -> Double? {
        switch doing {
        case .openFolder, .refresh: return folderLimit
        case .openFile: return fileLimit
        default: return nil
        }
    }

    private static let lock = NSLock()
    private static var newest: (doing: NXDoing, at: TimeInterval)?
    /// What was done last, when that isn't long ago.
    static func last(within seconds: Double = 10, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> NXDoing? {
        lock.withLock { newest.flatMap { now - $0.at <= seconds ? $0.doing : nil } }
    }

    /// A step that takes no time of its own, such as another tab.
    static func did(_ doing: NXDoing, at place: NXPlace? = nil, kind: String? = nil, count: Int? = nil, log: NXDiagnostics = .shared) {
        write(doing, at: place, kind: kind, count: count, more: [:], id: NXDiagnostics.operation, log: log)
    }

    /// A step that has just ended, `began` in `systemUptime`. `parts`: where the time went.
    static func ended(_ doing: NXDoing, at place: NXPlace? = nil, kind: String? = nil, count: Int? = nil, began: TimeInterval,
                      now: TimeInterval = ProcessInfo.processInfo.systemUptime, parts: NXParts? = nil,
                      id: String = NXDiagnostics.operation, log: NXDiagnostics = .shared,
                      file: StaticString = #fileID, line: UInt = #line) {
        let took = max(now - began, 0)
        var more: [String: Any] = ["elapsed_ms": Int64((took * 1000).rounded())]
        if let limit = limit(doing), took > limit {
            more["slow"] = true
            let place = NXCodePlace(file, line)
            more["src_file"] = place.file
            more["src_line"] = place.line
            more.merge(parts?.milliseconds ?? [:]) { kept, _ in kept }
        }
        write(doing, at: place, kind: kind, count: count, more: more, id: id, log: log)
    }

    private static func write(_ doing: NXDoing, at place: NXPlace?, kind: String?, count: Int?, more: [String: Any], id: String, log: NXDiagnostics) {
        lock.withLock { newest = (doing, ProcessInfo.processInfo.systemUptime) }
        var fields = more
        fields["doing"] = doing.rawValue
        if let place {
            fields["place"] = place.kind.rawValue
            if let way = place.way { fields["transport"] = way.rawValue }
        }
        if let kind { fields["kind"] = NXProblem.word(kind) }
        if let count { fields["count"] = count }
        log.step(fields: fields, id: id)
    }

    /// At the start of the app: whether the last run ended in front, which it only does when it crashed or iOS ended it.
    static func launched(defaults: UserDefaults = .standard, log: NXDiagnostics = .shared) {
        log.launch(lastRun: defaults.string(forKey: runKey).flatMap(NXDoing.init(rawValue:)))
        defaults.removeObject(forKey: runKey)
    }
    static func front(defaults: UserDefaults = .standard, log: NXDiagnostics = .shared) { moved(.front, defaults, log) }
    static func behind(defaults: UserDefaults = .standard, log: NXDiagnostics = .shared) { moved(.behind, defaults, log) }
    private static let runKey = "nx.run.ended"
    private static func moved(_ to: NXDoing, _ defaults: UserDefaults, _ log: NXDiagnostics) {
        guard defaults.string(forKey: runKey) != to.rawValue else { return }
        defaults.set(to.rawValue, forKey: runKey)
        did(to, log: log)
    }
}

/// Where the time of one step went. The step puts it into the task, so that what reads a folder or a file can add to it.
final class NXParts: @unchecked Sendable {
    enum Part: String, CaseIterable {
        case list = "list_ms", facts = "facts_ms", icloud = "icloud_ms", wait = "wait_ms", sort = "sort_ms", load = "load_ms"
    }

    @TaskLocal static var current: NXParts?
    private let lock = NSLock()
    private var seconds: [Part: Double] = [:]

    func add(_ part: Part, _ time: Double) { lock.withLock { seconds[part, default: 0] += max(time, 0) } }
    var milliseconds: [String: Any] {
        lock.withLock { Dictionary(uniqueKeysWithValues: seconds.map { ($0.key.rawValue, Int64(($0.value * 1000).rounded()) as Any) }) }
    }

    func measure<T>(_ part: Part, _ work: () throws -> T) rethrows -> T {
        let began = ProcessInfo.processInfo.systemUptime
        defer { add(part, ProcessInfo.processInfo.systemUptime - began) }
        return try work()
    }

    /// Without a step nothing is measured.
    static func measure<T>(_ parts: NXParts?, _ part: Part, _ work: () throws -> T) rethrows -> T {
        guard let parts else { return try work() }
        return try parts.measure(part, work)
    }

    /// For the step that is running, if there is one.
    static func measure<T>(_ part: Part, _ work: () async throws -> T) async rethrows -> T {
        guard let current else { return try await work() }
        let began = ProcessInfo.processInfo.systemUptime
        defer { current.add(part, ProcessInfo.processInfo.systemUptime - began) }
        return try await work()
    }
}

/// While the app is in front, the thread that draws the screen is asked four times a second. When it takes half a second or longer to
/// answer, one line says how long. What asks doesn't wait itself, and it asks nothing new before the answer is there.
final class NXStuckWatch: @unchecked Sendable {
    static let shared = NXStuckWatch()
    static let every = 0.25, limit = 0.5

    private let screen: DispatchQueue
    private let log: NXDiagnostics
    private let queue = DispatchQueue(label: "NewExplorer.StuckWatch", qos: .userInitiated)
    // Only touched on `queue`.
    private var timer: DispatchSourceTimer?
    private var asked = false
    private var run = 0

    init(screen: DispatchQueue = .main, log: NXDiagnostics = .shared) {
        self.screen = screen
        self.log = log
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            run += 1
            asked = false
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.every, repeating: Self.every, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.ask() }
            self.timer = timer
            timer.resume()
        }
    }

    /// Behind another app iOS stops the app, which isn't being stuck. An answer that comes after this counts for nothing.
    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            run += 1
        }
    }

    private func ask() {
        guard !asked else { return }
        asked = true
        let now = run, sent = ProcessInfo.processInfo.systemUptime
        screen.async { [weak self] in
            let took = ProcessInfo.processInfo.systemUptime - sent
            self?.queue.async { self?.answered(run: now, took: took) }
        }
    }

    private func answered(run answeredRun: Int, took: Double) {
        guard answeredRun == run else { return }
        asked = false
        guard timer != nil, took >= Self.limit else { return }
        var fields: [String: Any] = ["elapsed_ms": Int64((took * 1000).rounded())]
        // What was done before the screen stopped answering.
        if let last = NXStep.last(within: took + 10) { fields["doing"] = last.rawValue }
        log.problem("stuck", fields: fields, id: "")
    }
}

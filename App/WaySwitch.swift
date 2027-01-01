import Combine
import Foundation

/// Build 85: a tap on a way that isn't in use. The way that is in use stays until the other one has answered, so a switch that fails
/// changes nothing, and every copy goes on. What was chosen is in `ChosenWay`.
@MainActor
final class WaySwitch: ObservableObject {
    struct Try: Equatable {
        /// The PC's certificate.
        let pc: String
        let link: CompanionLink
        /// The other way is there and stays in use for now.
        var otherStays = false
        /// The PC has to answer within this time. Nil: as long as it needs.
        var seconds: Double?
        /// Build 86: the PC has answered, and its connection is being made ready.
        var found = false
        /// Build 86: Connect found no cable to this PC. When one comes meanwhile, it counts.
        var takesCable = false
    }
    struct No: Equatable {
        let of: Try
        let words: String
    }
    /// Build 86: what becomes of the connection after the answer. `waits`: the link is busy with another PC's copy and goes to this one afterwards.
    enum Ready: Equatable { case yes(CompanionLink), waits(String), no(String) }
    enum End: Equatable { case works, waits, no(String?) }
    static let shared = WaySwitch()
    /// The red one is seen for this long.
    static let showsNo: Double = 5

    @Published private(set) var trying: Try?
    @Published private(set) var no: No?
    /// Counts, for the haptic, the small shake and the open folders, which follow the choice.
    @Published private(set) var failures = 0
    @Published private(set) var switched = 0
    /// The last connection to a PC has just broken by itself. Red for as long as a failed switch.
    @Published private(set) var broke = false
    /// Build 86: the PC has answered at home and its connection didn't get ready. So for a minute, or until the next try, its page doesn't say that
    /// nothing answers there.
    @Published private(set) var notReady: No?
    static let showsNotReady: Double = 60
    /// Build 86: the PC has answered, and the link goes to it after another PC's copy. It is connected only then, and the sign for success comes then.
    @Published private(set) var waiting: No?

    private let chosen: ChosenWay
    private let reach: @MainActor (Try) async -> Bool
    /// Build 86: after the answer. True: the link goes to this PC now. False: only look how it stands. Nil: nobody wants it there any more.
    private let ready: @MainActor (Try, Bool) async -> Ready?
    private let showsNo: Double
    private let looksAgain: Double
    private let isOnWiFi: () -> Bool
    private var clearing: Task<Void, Never>?
    private var forgetting: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    /// Connect goes through its ways now (`BestWay`).
    private var connects = false

    /// A test that gives only its own `reach` has a connection that is ready at once.
    init(chosen: ChosenWay = .shared, showsNo: Double = WaySwitch.showsNo, looksAgain: Double = 0.5, isOnWiFi: @escaping () -> Bool = { WiFiStatus.shared.isOnWiFi },
         reach: (@MainActor (Try) async -> Bool)? = nil, ready: (@MainActor (Try, Bool) async -> Ready?)? = nil) {
        self.chosen = chosen
        self.showsNo = showsNo
        self.looksAgain = looksAgain
        self.isOnWiFi = isOnWiFi
        self.ready = ready ?? (reach == nil ? { await USBBridgeService.shared.getsReady($0, begins: $1) } : { one, _ in .yes(one.link) })
        self.reach = reach ?? { await USBBridgeService.shared.reaches($0) }
    }

    nonisolated static func name(_ link: CompanionLink) -> String { link == .usb ? "the cable" : "Wi-Fi" }
    nonisolated private static func atTheBeginning(_ link: CompanionLink) -> String { link == .usb ? "The cable" : "Wi-Fi" }

    nonisolated static func tryingTitle(_ one: Try) -> String { one.found ? "PC found. Connecting…" : "Connecting over \(name(one.link))…" }
    nonisolated static func noTitle(_ one: Try) -> String { one.otherStays ? "\(atTheBeginning(one.link)) \(one.found ? "didn’t get ready" : "didn’t answer")" : "Not connected" }
    /// "The cable stays in use".
    nonisolated static func stays(_ one: Try) -> String? { one.otherStays ? "\(atTheBeginning(other(one.link))) stays in use" : nil }
    /// Build 86: off Wi-Fi nothing was looked for there, so it doesn't say that the PC wasn't found.
    nonisolated static func notFound(onWiFi: Bool) -> String { onWiFi ? "Not found on the cable or in this Wi-Fi. Is the PC on, and is the Companion open?" : "This iPhone isn’t on Wi-Fi. Join the Wi-Fi of the PC, or connect the cable." }
    /// The cable was the last way that was tried, and there is no other one.
    nonisolated static let cableSaysNothing = "The cable didn’t answer. Is the Companion open on the PC?"
    /// Build 86: when nobody has said why.
    nonisolated static let isNotReady = "Your PC answers, but it isn’t connected yet. Tap Connect again in a moment."

    nonisolated static func tryingWords(_ one: Try) -> String { tryingTitle(one) + (stays(one).map { " \($0) until it works." } ?? "") }
    /// `why`: the PC was found, and this stood in the way then.
    nonisolated static func noWords(_ one: Try, onWiFi: Bool, why: String? = nil) -> String {
        stays(one).map { "\(noTitle(one)). \(why.map { $0 + " " } ?? "")\($0). Copies go on." } ?? why ?? (one.link == .usb && !onWiFi ? cableSaysNothing : notFound(onWiFi: onWiFi))
    }
    nonisolated static func saysNo(_ one: Try, onWiFi: Bool, why: String?) -> No {
        var one = one
        one.found = why != nil
        return No(of: one, words: noWords(one, onWiFi: onWiFi, why: why))
    }
    nonisolated static func other(_ link: CompanionLink) -> CompanionLink { link == .usb ? .wifi : .usb }

    /// True when the way works and is used from now on.
    @discardableResult
    func choose(_ one: Try) async -> Bool {
        guard trying == nil, !connects else { return false }
        forgetAll()
        let end = await attempt(one)
        if case let .no(why) = end { say(Self.saysNo(one, onWiFi: isOnWiFi(), why: why), found: why != nil) }
        return end == .works
    }

    /// Build 86: Connect, with more than one way. Nobody can begin another try between two of them.
    func connect(_ ways: @MainActor () async -> No?) async {
        guard trying == nil, !connects else { return }
        connects = true
        defer { connects = false }
        forgetAll()
        guard let no = await ways() else { return }
        let found = notReady != nil
        // The PC answered on one way, and after that another one failed: its words are the last ones.
        if found { noteNotReady(no) }
        say(no, found: found)
    }

    private func forgetAll() {
        for task in [clearing, forgetting, watching] { task?.cancel() }
        no = nil
        notReady = nil
        waiting = nil
        broke = false
    }

    /// One way. What to say when it doesn't work is the matter of `choose` and of Connect.
    func attempt(_ one: Try) async -> End {
        trying = one
        defer { trying = nil }
        var one = one
        let began = ProcessInfo.processInfo.systemUptime
        if let most = one.seconds { one.found = await BestWay.within(most) { [reach = self.reach, one] in await reach(one) } } else { one.found = await reach(one) }
        guard one.found else { return .no(nil) }
        // Build 86: an answer isn't a connection yet.
        trying = one
        switch await ready(one, true) {
        case let .yes(link)?:
            works(one, over: link, began: began)
            return .works
        case let .waits(words)?:
            waiting = No(of: one, words: words)
            watch(one)
            return .waits
        case let .no(words)?:
            if !one.otherStays { noteNotReady(No(of: one, words: words)) }
            return .no(words)
        case nil: return .no(Self.isNotReady)
        }
    }

    private func works(_ one: Try, over link: CompanionLink, began: Double) {
        waiting = nil
        notReady = nil
        // Wi-Fi stays chosen only when the cable was there too. After Connect without a cable, the next cable counts first, as always.
        chosen.choose(one.otherStays ? one.link : .usb, for: one.pc)
        switched += 1
        NXStep.ended(.switchWay, at: .pc(link), began: began)
    }

    private func say(_ one: No, found: Bool) {
        no = No(of: one.of, words: NXProblem.hint(one.words, doing: .switchWay, at: .pc(one.of.link),
                                                 why: found ? .cantConnect : isOnWiFi() || one.of.otherStays ? .noAnswer : .offline))
        failures += 1
        clearSoon()
    }

    /// Until the copy of the other PC has ended, and then until this PC is connected or not.
    private func watch(_ one: Try) {
        watching = Task { [weak self, looksAgain] in
            while true {
                try? await Task.sleep(nanoseconds: UInt64(looksAgain * 1_000_000_000))
                guard !Task.isCancelled, let now = await self?.ready(one, false), !Task.isCancelled else {
                    if !Task.isCancelled { self?.waiting = nil }
                    return
                }
                guard let self, self.waiting?.of == one else { return }
                switch now {
                case let .yes(link): return self.works(one, over: link, began: ProcessInfo.processInfo.systemUptime)
                case let .waits(words): if self.waiting?.words != words { self.waiting = No(of: one, words: words) }
                case let .no(words):
                    self.waiting = nil
                    if !one.otherStays { self.noteNotReady(No(of: one, words: words)) }
                    return self.say(Self.saysNo(one, onWiFi: self.isOnWiFi(), why: words), found: true)
                }
            }
        }
    }

    /// Only for one that broke while the app was in front. A PC that simply isn't there stays grey.
    func lastOneBroke() {
        guard trying == nil, no == nil else { return }
        clearing?.cancel()
        broke = true
        clearSoon()
    }

    private func noteNotReady(_ one: No) {
        notReady = one
        forgetting?.cancel()
        forgetting = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.showsNotReady * 1_000_000_000))
            if !Task.isCancelled { self?.notReady = nil }
        }
    }

    /// Build 86: it is connected now, on whatever way. So no words of a try stay, and one that waited is done.
    func isHere(_ pc: String?) {
        if let waiting, waiting.of.pc == pc, !waiting.of.otherStays {
            watching?.cancel()
            works(waiting.of, over: waiting.of.link, began: ProcessInfo.processInfo.systemUptime)
        }
        if notReady?.of.pc == pc { notReady = nil }
        if let no, no.of.pc == pc, !no.of.otherStays { self.no = nil }
    }

    /// Build 86: Connect went on to Away, and Away says itself how it went.
    func awaySpeaks() { notReady = nil }

    /// Build 86: what stands under Connect of this PC, as far as the last try at home knows it. Red only when it is a no.
    func words(for pc: String?) -> (String, isRed: Bool)? {
        if let trying, trying.pc == pc { return (Self.tryingWords(trying), false) }
        if let no, no.of.pc == pc { return (no.words, true) }
        if let waiting, waiting.of.pc == pc { return (waiting.words, false) }
        return notReady.flatMap { $0.of.pc == pc ? ($0.words, true) : nil }
    }

    private func clearSoon() {
        let wait = showsNo
        clearing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.no = nil
            self?.broke = false
        }
    }
}

/// Build 86: one Connect for every way: the cable, then Wi-Fi at home, then Away with Face ID. Red words come only after the last one, and they are
/// its own.
@MainActor
enum BestWay {
    /// Where Away can be tried too, the Wi-Fi gets this long. At home the PC answers at once, and in another Wi-Fi it can't.
    nonisolated static let homeAtMost = 3.0
    /// How a try over Away ended. `stopped`: by the person, at Face ID for example.
    enum AwayEnd: Equatable { case open, stopped, no(String) }

    /// What goes to this PC over the cable. A cable to another PC doesn't count.
    nonisolated static func isCable(to peer: String?, of pc: String?) -> Bool { pc != nil && CompanionPeer.same(peer, pinned: pc) }

    /// `cable`: the cable to this PC is ready now. It is asked again before Away. `away`: nil when it isn't set up for this PC.
    static func connect(to pc: String, with ways: WaySwitch, cable: @MainActor () -> Bool, onWiFi: @MainActor () -> Bool, away: (@MainActor () async -> AwayEnd)?) async {
        await ways.connect {
            var last: WaySwitch.No?
            /// Nil: it is connected, or it waits for the link.
            @MainActor func tryHome(_ link: CompanionLink, seconds: Double? = nil, takesCable: Bool = false, says: Bool = true) async -> Bool {
                let one = WaySwitch.Try(pc: pc, link: link, seconds: seconds, takesCable: takesCable)
                guard case let .no(why) = await ways.attempt(one) else { return true }
                // The Wi-Fi was looked at too, and nothing answered there: then the words name both.
                let answered = ways.notReady != nil
                let bothAreSilent = last?.of.link == .wifi && !answered
                if says { last = WaySwitch.saysNo(one, onWiFi: (one.link == .wifi || bothAreSilent) && onWiFi(), why: why) }
                return false
            }
            let hadCable = cable()
            if hadCable, await tryHome(.usb) { return nil }
            let looksAtWiFi = onWiFi()
            // Without any way, this one only says why.
            if looksAtWiFi || !hadCable && away == nil,
               await tryHome(.wifi, seconds: away == nil ? nil : homeAtMost, takesCable: !hadCable) { return nil }
            // The cable can have come meanwhile. One that has said nothing before gets one more short look, and says nothing new.
            if looksAtWiFi || !hadCable, cable(), await tryHome(.usb, seconds: hadCable ? homeAtMost : nil, says: !hadCable) { return nil }
            guard let away else { return last }
            if await away() != .stopped { ways.awaySpeaks() }
            return nil
        }
    }

    /// Build 86: after the answer at home, until the connection is up. `cable`: one to this PC is there, and it answers. `waits`: the words while
    /// the link is busy with another PC's copy. `no`: why the link gave up.
    static func getsReady(_ one: WaySwitch.Try, within seconds: Double, hasCable: @MainActor () -> Bool, cableAnswers: @MainActor () async -> Bool,
                          isLinked: @MainActor () -> Bool, waits: @MainActor () -> String?, no: @MainActor () -> String?) async -> WaySwitch.Ready {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        var askedCable = !one.takesCable
        while true {
            if isLinked() { return .yes(.wifi) }
            if !askedCable, hasCable() {
                askedCable = true
                if await cableAnswers() { return .yes(.usb) }
                continue
            }
            if let words = waits() { return .waits(words) }
            guard ProcessInfo.processInfo.systemUptime < end, !Task.isCancelled else { return .no(no() ?? WaySwitch.isNotReady) }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// The answer, or no after this time. One that comes later changes nothing here.
    static func within(_ seconds: Double, _ ask: @escaping @MainActor () async -> Bool) async -> Bool {
        final class Once { var go: CheckedContinuation<Bool, Never>?; func say(_ yes: Bool) { go?.resume(returning: yes); go = nil } }
        let once = Once()
        return await withCheckedContinuation { go in
            once.go = go
            let asks = Task { @MainActor in once.say(await ask()) }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                asks.cancel()
                once.say(false)
            }
        }
    }
}

extension PCRow {
    /// Build 86: what stands under Connect, and whether it is a no. The newest comes first: what is tried now, then the copy of another PC that it
    /// waits for, then the last way that failed, and after that how this PC can be reached.
    @MainActor
    func underConnect(isOpening: Bool, ways: WaySwitch, problem: AwayProblem?, busy: String?, onWiFi: Bool) -> (String, isRed: Bool) {
        if isOpening { return (AwayWords.seconds, false) }
        if ways.trying?.pc != fingerprint, waits { return (LinkTurn.words(busy: busy), false) }
        if let problem, problem.shows(on: self) { return (problem.words, true) }
        if let words = ways.words(for: fingerprint) { return words }
        switch outside() {
        case .nothing: return (WaySwitch.notFound(onWiFi: onWiFi), false)
        case let .shows(until): return (AwayWords.nothingAtHome(until: until), false)
        case .mayBeOpen: return (AwayWords.mayBeOpen, false)
        case .didntAnswer: return (AwayWords.noAnswer, true)
        case .turnedAway: return (AwayWords.notLetIn, true)
        }
    }
}

#if DEBUG
extension WaySwitch {
    /// For the pictures of every screen: a way that didn't answer, and it stays.
    func showForScreens(_ one: Try) { no = No(of: one, words: Self.noWords(one, onWiFi: true)) }
}
#endif

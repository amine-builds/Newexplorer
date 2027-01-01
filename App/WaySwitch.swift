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
        /// Build 86: Connect tries another way after this one, so a no isn't shown (`BestWay`).
        var goesOn = false
        /// The PC has to answer within this time. Nil: as long as it needs.
        var seconds: Double?
        /// Build 86: the PC has answered, and its connection is being made ready.
        var found = false
    }
    struct No: Equatable {
        let of: Try
        let words: String
    }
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

    private let chosen: ChosenWay
    private let reach: @MainActor (Try) async -> Bool
    /// Build 86: after the answer. Nil: the connection is ready. Otherwise why it isn't.
    private let ready: @MainActor (Try) async -> String?
    private let showsNo: Double
    private let isOnWiFi: () -> Bool
    private var clearing: Task<Void, Never>?
    private var forgetting: Task<Void, Never>?

    /// A test that gives only its own `reach` has a connection that is ready at once.
    init(chosen: ChosenWay = .shared, showsNo: Double = WaySwitch.showsNo, isOnWiFi: @escaping () -> Bool = { WiFiStatus.shared.isOnWiFi },
         reach: (@MainActor (Try) async -> Bool)? = nil, ready: (@MainActor (Try) async -> String?)? = nil) {
        self.chosen = chosen
        self.showsNo = showsNo
        self.isOnWiFi = isOnWiFi
        self.ready = ready ?? (reach == nil ? { await USBBridgeService.shared.getsReady($0) } : { _ in nil })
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
    nonisolated static func other(_ link: CompanionLink) -> CompanionLink { link == .usb ? .wifi : .usb }

    /// True when the way works and is used from now on.
    @discardableResult
    func choose(_ one: Try) async -> Bool {
        guard trying == nil else { return false }
        clearing?.cancel()
        no = nil
        notReady = nil
        broke = false
        trying = one
        var one = one
        let began = ProcessInfo.processInfo.systemUptime
        if let most = one.seconds { one.found = await BestWay.within(most) { [reach = self.reach, one] in await reach(one) } } else { one.found = await reach(one) }
        // Build 86: an answer isn't a connection yet.
        var why: String?
        if one.found {
            trying = one
            why = await ready(one)
        }
        let works = one.found && why == nil
        trying = nil
        if let why, !one.otherStays { noteNotReady(No(of: one, words: why)) }
        let place = NXPlace.pc(one.link)
        if works {
            // Wi-Fi stays chosen only when the cable was there too. After Connect without a cable, the next cable counts first, as always.
            chosen.choose(one.otherStays ? one.link : .usb, for: one.pc)
            switched += 1
            NXStep.ended(.switchWay, at: place, began: began)
        } else if !one.goesOn {
            let onWiFi = isOnWiFi()
            no = No(of: one, words: NXProblem.hint(Self.noWords(one, onWiFi: onWiFi, why: why), doing: .switchWay, at: place,
                                                     why: why != nil ? .cantConnect : onWiFi || one.otherStays ? .noAnswer : .offline))
            failures += 1
            clearSoon()
        }
        return works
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

    /// Build 86: it is connected now, on whatever way.
    func isHere(_ pc: String?) { if let notReady, notReady.of.pc == pc { self.notReady = nil } }

    /// Build 86: what stands under Connect of this PC, as far as the last try at home knows it. Red only when it is a no.
    func words(for pc: String?) -> (String, isRed: Bool)? {
        if let trying, trying.pc == pc { return (Self.tryingWords(trying), false) }
        if let no, no.of.pc == pc { return (no.words, true) }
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

/// Build 86: one Connect for every way: the cable, then Wi-Fi at home, then Away with Face ID. Red words come only after the last one.
@MainActor
enum BestWay {
    enum Way: Equatable { case home(WaySwitch.Try), away }
    /// Where Away can be tried too, the Wi-Fi gets this long. At home the PC answers at once, and in another Wi-Fi it can't.
    nonisolated static let homeAtMost = 3.0

    /// The ways to this PC now, in their order. Off Wi-Fi, without a cable and without Away, the first one only says why.
    nonisolated static func ways(to pc: String, cable: Bool, onWiFi: Bool, away: Bool) -> [Way] {
        let links: [CompanionLink] = (cable ? [.usb] : []) + (onWiFi || !cable && !away ? [.wifi] : [])
        let home = links.map { link in
            WaySwitch.Try(pc: pc, link: link, goesOn: away || link != links.last, seconds: away && link == .wifi ? homeAtMost : nil)
        }
        return home.map(Way.home) + (away ? [.away] : [])
    }

    static func connect(_ ways: [Way], home: (WaySwitch.Try) async -> Bool, away: () async -> Void) async {
        for way in ways {
            switch way {
            case let .home(one): if await home(one) { return }
            case .away: await away()
            }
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

#if DEBUG
extension WaySwitch {
    /// For the pictures of every screen: a way that didn't answer, and it stays.
    func showForScreens(_ one: Try) { no = No(of: one, words: Self.noWords(one, onWiFi: true)) }
}
#endif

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
        /// No longer than this. Nil: as long as it needs.
        var seconds: Double?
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

    private let chosen: ChosenWay
    private let reach: @MainActor (Try) async -> Bool
    private let showsNo: Double
    private let isOnWiFi: () -> Bool
    private var clearing: Task<Void, Never>?

    init(chosen: ChosenWay = .shared, showsNo: Double = WaySwitch.showsNo, isOnWiFi: @escaping () -> Bool = { WiFiStatus.shared.isOnWiFi },
         reach: @escaping @MainActor (Try) async -> Bool = { await USBBridgeService.shared.reaches($0) }) {
        self.chosen = chosen
        self.showsNo = showsNo
        self.isOnWiFi = isOnWiFi
        self.reach = reach
    }

    nonisolated static func name(_ link: CompanionLink) -> String { link == .usb ? "the cable" : "Wi-Fi" }
    nonisolated private static func atTheBeginning(_ link: CompanionLink) -> String { link == .usb ? "The cable" : "Wi-Fi" }

    nonisolated static func tryingTitle(_ one: Try) -> String { "Connecting over \(name(one.link))…" }
    nonisolated static func noTitle(_ one: Try) -> String { one.otherStays ? "\(atTheBeginning(one.link)) didn’t answer" : "Not connected" }
    /// "The cable stays in use".
    nonisolated static func stays(_ one: Try) -> String? { one.otherStays ? "\(atTheBeginning(other(one.link))) stays in use" : nil }
    /// Build 86: off Wi-Fi nothing was looked for there, so it doesn't say that the PC wasn't found.
    nonisolated static func notFound(onWiFi: Bool) -> String { onWiFi ? "Not found on the cable or in this Wi-Fi. Is the PC on, and is the Companion open?" : "This iPhone isn’t on Wi-Fi. Join the Wi-Fi of the PC, or connect the cable." }
    /// The cable was the last way that was tried, and there is no other one.
    nonisolated static let cableSaysNothing = "The cable didn’t answer. Is the Companion open on the PC?"

    nonisolated static func tryingWords(_ one: Try) -> String { tryingTitle(one) + (stays(one).map { " \($0) until it works." } ?? "") }
    nonisolated static func noWords(_ one: Try, onWiFi: Bool) -> String { stays(one).map { "\(noTitle(one)). \($0). Copies go on." } ?? (one.link == .usb && !onWiFi ? cableSaysNothing : notFound(onWiFi: onWiFi)) }
    nonisolated static func other(_ link: CompanionLink) -> CompanionLink { link == .usb ? .wifi : .usb }

    /// True when the way works and is used from now on.
    @discardableResult
    func choose(_ one: Try) async -> Bool {
        guard trying == nil else { return false }
        clearing?.cancel()
        no = nil
        broke = false
        trying = one
        let began = ProcessInfo.processInfo.systemUptime
        let works: Bool
        if let most = one.seconds { works = await BestWay.within(most) { [reach = self.reach] in await reach(one) } } else { works = await reach(one) }
        trying = nil
        let place = NXPlace.pc(one.link)
        if works {
            // Wi-Fi stays chosen only when the cable was there too. After Connect without a cable, the next cable counts first, as always.
            chosen.choose(one.otherStays ? one.link : .usb, for: one.pc)
            switched += 1
            NXStep.ended(.switchWay, at: place, began: began)
        } else if !one.goesOn {
            let onWiFi = isOnWiFi()
            no = No(of: one, words: NXProblem.hint(Self.noWords(one, onWiFi: onWiFi), doing: .switchWay, at: place, why: onWiFi || one.otherStays ? .noAnswer : .offline))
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

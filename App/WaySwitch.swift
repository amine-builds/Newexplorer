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
    private var clearing: Task<Void, Never>?

    init(chosen: ChosenWay = .shared, showsNo: Double = WaySwitch.showsNo, reach: @escaping @MainActor (Try) async -> Bool = { await USBBridgeService.shared.reaches($0) }) {
        self.chosen = chosen
        self.showsNo = showsNo
        self.reach = reach
    }

    nonisolated static func name(_ link: CompanionLink) -> String { link == .usb ? "the cable" : "Wi-Fi" }
    nonisolated private static func atTheBeginning(_ link: CompanionLink) -> String { link == .usb ? "The cable" : "Wi-Fi" }

    nonisolated static func tryingTitle(_ one: Try) -> String { "Connecting over \(name(one.link))…" }
    nonisolated static func noTitle(_ one: Try) -> String { one.otherStays ? "\(atTheBeginning(one.link)) didn’t answer" : "Not connected" }
    /// "The cable stays in use".
    nonisolated static func stays(_ one: Try) -> String? { one.otherStays ? "\(atTheBeginning(other(one.link))) stays in use" : nil }
    nonisolated static let isItOn = "Not found on the cable or in this Wi-Fi. Is the PC on, and is the Companion open?"

    nonisolated static func tryingWords(_ one: Try) -> String { tryingTitle(one) + (stays(one).map { " \($0) until it works." } ?? "") }
    nonisolated static func noWords(_ one: Try) -> String { stays(one).map { "\(noTitle(one)). \($0). Copies go on." } ?? isItOn }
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
        let works = await reach(one)
        trying = nil
        let place = NXPlace.pc(one.link)
        if works {
            // Wi-Fi stays chosen only when the cable was there too. After Connect without a cable, the next cable counts first, as always.
            chosen.choose(one.otherStays ? one.link : .usb, for: one.pc)
            switched += 1
            NXStep.ended(.switchWay, at: place, began: began)
        } else {
            no = No(of: one, words: NXProblem.hint(Self.noWords(one), doing: .switchWay, at: place, why: .noAnswer))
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

#if DEBUG
extension WaySwitch {
    /// For the pictures of every screen: a way that didn't answer, and it stays.
    func showForScreens(_ one: Try) { no = No(of: one, words: Self.noWords(one)) }
}
#endif

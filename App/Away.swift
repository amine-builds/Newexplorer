import Foundation

// Build 86: Away opens a PC from outside its home network. Here stands what the app remembers of it, what it says, and when a copy
// that began at home may go on from outside. The key is in AwayKey.swift, the way in AwayWay.swift.

enum Away {
    /// The switch for all of it in the app. False: the page of a PC says "Comes with Build 86", no copy asks, and nothing is tried from outside.
    static let isBuilt = true
    /// Open without an end.
    static let always = Date.distantFuture

    /// "today, 18:40", "tomorrow, 06:40", "6 Jan, 18:40", with the clock and the order that the iPhone uses.
    static func time(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        switch calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0 {
        case 0: return "today, " + clock
        case 1: return "tomorrow, " + clock
        default: return date.formatted(.dateTime.day().month(.abbreviated)) + ", " + clock
        }
    }

    /// On mobile data and in Low Data Mode the small pictures of a PC outside aren't loaded by themselves.
    static func loadsPictures(over link: CompanionLink, costly: Bool) -> Bool { link != .away || !costly }
}

/// What a PC has said about its Away, in the last answer about itself. Kept with the trusted PC and gone with its trust. All of it can be
/// old: outside, the iPhone can't know that somebody has closed Away at the PC.
struct PCAway: Codable, Equatable, Sendable {
    /// The PC lets this iPhone in from outside.
    var allowed: Bool
    /// Open until then, by this iPhone's clock. Nil: closed. The PC says how many seconds are left, so two clocks that differ do no harm.
    /// `Away.always`: until somebody closes it at the PC.
    var until: Date?
    var address: String?
    var port: Int?
    var heard: Date
    /// A try from outside had no answer since then.
    var unanswered: Date?
    /// The PC has turned this iPhone away since then. At home the PC says how it really stands.
    var turnedAway: Date?
    /// The PC has a key of this iPhone. Nil: it hasn't said it.
    var key: Bool?
    /// The door's own certificate: SHA-256, 64 upper-case hex digits. The iPhone gives its key to no other door.
    var door: String?
    /// The one that the door takes later, while Away is always open. Until then `door` is right.
    var doorNext: String?

    /// The field `away` of the PC's answer. Nil: a Companion that has no Away. What doesn't fit is left out.
    init?(_ field: Any?, now: Date = Date()) {
        guard let o = field as? [String: Any], let allowed = o["allowed"] as? Bool else { return nil }
        self.allowed = allowed
        heard = now
        guard allowed else { return }
        if o["open"] as? Bool == true {
            if o["always"] as? Bool == true { until = Away.always }
            else if let left = Self.number(o["left"], 1...7 * 24 * 3600) { until = now.addingTimeInterval(TimeInterval(left)) }
        }
        port = Self.number(o["port"], 1024...65535)
        key = o["key"] as? Bool
        door = CompanionPeer.normalized(o["door"] as? String)
        doorNext = CompanionPeer.normalized(o["door_next"] as? String)
        if let text = o["address"] as? String, (1...253).contains(text.utf8.count),
           text.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }) { address = text }
    }

    private static func number(_ value: Any?, _ range: ClosedRange<Int>) -> Int? {
        guard let n = value as? NSNumber, let whole = Int(exactly: n.doubleValue), range.contains(whole) else { return nil }
        return whole
    }

    /// When the time is over, it is closed without anybody saying so.
    func isOpen(now: Date = Date()) -> Bool { until.map { $0 > now } ?? false }

    /// The same as `old`, only heard again: it isn't written down each time.
    func isOldNews(after old: PCAway?) -> Bool {
        guard let old, allowed == old.allowed, address == old.address, port == old.port, key == old.key, door == old.door, doorNext == old.doorNext,
              old.unanswered == nil, old.turnedAway == nil, heard.timeIntervalSince(old.heard) < 60 else { return false }
        switch (until, old.until) {
        case (nil, nil): return true
        case let (new?, last?): return abs(new.timeIntervalSince(last)) < 5
        default: return false
        }
    }
}

/// The row Away on the page of a PC: a line, and one word at the right.
enum AwayRow: Equatable {
    case comes, older, notSetUp, closed, open(Date), inUse(Date), unanswered

    /// `inUse`: something of this PC runs over Away now. When its time is over, nothing does any more. `hasKey`: this iPhone has its key.
    init(_ away: PCAway?, hasKey: Bool = true, inUse: Bool, built: Bool = Away.isBuilt, now: Date = Date()) {
        guard built else { self = .comes; return }
        guard let away else { self = .older; return }
        let until = away.isOpen(now: now) ? away.until : nil
        if inUse, let until { self = .inUse(until) }
        else if !away.allowed || !hasKey || away.key == false || away.turnedAway != nil { self = .notSetUp }
        else if away.unanswered != nil, until != nil { self = .unanswered }
        else { self = until.map(AwayRow.open) ?? .closed }
    }

    /// `atHome`: the PC is here, over the cable or Wi-Fi.
    func words(atHome: Bool = true, now: Date = Date()) -> String {
        switch self {
        case .comes: return "Comes with Build 86"
        case .older: return "Update NewExplorer Companion on this PC"
        case .notSetUp: return atHome ? "Reach this PC from outside" : "Not set up. You need to be at home."
        case .closed: return "You open it on the PC"
        case let .open(until), let .inUse(until): return until == Away.always ? "Until you close it on the PC" : "Until " + Away.time(until, now: now)
        case .unanswered: return "The PC may be off or asleep, or Away is closed"
        }
    }

    /// Nil: no word, or a button that belongs to the row.
    var word: String? {
        switch self {
        case .comes, .older, .notSetUp: return nil
        case .closed: return "Closed"
        case .open: return "Open"
        case .inUse: return "In use"
        case .unanswered: return "Didn’t answer"
        }
    }

    /// A tap on the word opens the PC.
    var opens: Bool { if case .open = self { return true } else { return false } }

    var isGreen: Bool {
        switch self {
        case .open, .inUse: return true
        default: return false
        }
    }

    /// For the report: how Away stands, never an address.
    var reportWord: String? {
        switch self {
        case .comes, .older: return nil
        case .notSetUp: return "not_set_up"
        case .closed: return "closed"
        case .open: return "open"
        case .inUse: return "in_use"
        case .unanswered: return "no_answer"
        }
    }

    /// With several PCs the one that says most.
    static func reportWord(_ rows: [AwayRow]) -> String? {
        let words = rows.compactMap(\.reportWord)
        return ["in_use", "open", "no_answer", "closed", "not_set_up"].first(where: words.contains)
    }
}

/// One copy that began at home. It never goes on from outside by itself, neither over mobile data nor in another Wi-Fi: it waits and asks
/// once. The answer counts for the rest of this copy, also when the network outside changes. Back at home it goes on by itself.
final class AwayChoice: @unchecked Sendable {
    enum State: Equatable, Sendable { case notAsked, asked, waits, goesOn }

    /// Wi-Fi may be gone for a moment at home too. Only after this long the copy asks.
    static let patience: TimeInterval = 10

    /// The network in which the copy began.
    let began: String?
    private let lock = NSLock()
    private var now = State.notAsked
    private var stuck = false
    private var isShut = false

    init(began: String?) { self.began = began }

    var state: State { lock.withLock { now } }
    /// The copy stands still because of the question or its answer.
    var isWaiting: Bool { lock.withLock { stuck && now != .goesOn } }
    var isAsking: Bool { lock.withLock { stuck && now == .asked } }

    /// Nothing at home answers, and the PC can be reached from outside. True: the copy may go there.
    func mayGoOn() -> Bool {
        lock.withLock {
            stuck = true
            isShut = false
            if now == .notAsked { now = .asked }
            return now == .goesOn
        }
    }

    /// Nothing at home answers, and the PC can't be reached from outside any more. True: somebody has chosen "Wait for my Wi-Fi", so the
    /// copy waits all the same.
    func keepsWaiting() -> Bool {
        lock.withLock {
            guard now == .waits else { return false }
            stuck = true
            isShut = true
            return true
        }
    }

    /// Whether "Go on now" leads anywhere.
    var canGoOn: Bool { lock.withLock { !isShut } }

    func answer(goOn: Bool) { lock.withLock { now = goOn ? .goesOn : .waits } }

    /// A way answers again, or the wait has ended. A question that nobody has answered comes again the next time.
    func isOver() {
        lock.withLock {
            stuck = false
            isShut = false
            if now == .asked { now = .notAsked }
        }
    }
}

/// The words of the question, of the bar and of the page of a PC.
enum AwayWords {
    /// The PC says the same (`ONLY_COPIES` in server.rs).
    static let onlyLooks = "From outside, NewExplorer only looks and copies. At home it can do this too."
    static let noAnswer = "Your PC doesn’t answer over Away. It may be off, asleep, Away is closed, or your internet address at home has changed."
    static let notLetIn = "This PC doesn’t let this iPhone in any more. Set up Away again at home."
    static let isOff = "This PC can’t be opened from outside now. Look at its page in My devices."
    static let locked = "Face ID or the code of this iPhone is needed to open this PC from outside. Open it again on its page in My devices."
    static let noCode = "This iPhone has no code, so anybody who has it could open your PC. Set one in Settings first, then try again."
    static let noAddress = "The PC hasn’t said where it can be reached from outside. Type its address in NewExplorer on the PC, under Away, and connect once at home."

    static let open = "Open it away from home", again = "Try again away from home", connecting = "Connecting away from home…", seconds = "This can take some seconds."
    /// A pane, when the last folder was one of a PC and this iPhone isn't on Wi-Fi. `opens`: the button for the way from outside is under it.
    static func notHere(_ pc: String, opens: Bool) -> String {
        "\(pc) isn’t here. This iPhone isn’t on Wi-Fi." + (opens ? "" : " At home, choose it again from the location menu.")
    }
    /// The same when this iPhone has come into a Wi-Fi since.
    static func wasNotHere(_ pc: String) -> String { "\(pc) wasn’t here when the app opened. Choose it again from the location menu." }
    static let mayBeOpen = "Nothing answers at home. As far as this iPhone knows, Away is closed. If you have opened it on the PC since, you can try."
    static func nothingAtHome(until: Date, now: Date = Date()) -> String { "Nothing answers at home. Away is open\(until == Away.always ? "" : " until " + Away.time(until, now: now))." }

    static let setUp = "Set up", waiting = "Waiting for the PC…", chooseAllow = "Choose Allow in NewExplorer on the PC."
    static let saidYes = "The PC said yes. Waiting until it’s done…"
    static let isSetUp = "Away is set up. Before you leave, open it on the PC."
    static let saidNo = "The PC said no. Tap Set up again, and choose Allow there.", tryAgain = "That didn’t work. Tap Set up again."
    static let notSaidYet = "The PC stopped answering before it said that it’s done. Look here again when the PC is in reach."
    static let turnOff = "Turn off Away on this iPhone", turnOffShort = "Turn off"
    static func turnOffWords(_ pc: String) -> String { "It can’t open \(pc) from outside then. To use it again, set it up at home." }

    static let title = "Go on away from home?", goOn = "Go on", wait = "Wait for my Wi-Fi", goOnNow = "Go on now"
    static let waits = "Waits for your Wi-Fi at home. Closing NewExplorer ends it."

    /// `left`: what is still to copy, when it is known.
    static func question(left: String?) -> String {
        "You left home, so the copy waits." + (left.map { " \($0) are still to copy." } ?? "") + " This may use mobile data."
    }

    /// The first line of the bar while the copy stands still.
    static func paused(finished: Int, of count: Int, name: String) -> String {
        count == 1 ? "Paused · " + name : "Paused · \(finished) of \(count) finished"
    }
}

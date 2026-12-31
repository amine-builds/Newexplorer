import Foundation

// Build 86: Away opens a PC from outside its home network. Here stands what the app remembers of it, what it says, and when a copy
// that began at home may go on from outside. There is no key for the door and no way through it in this version.

enum Away {
    /// False: the page of a PC says "Comes with Build 86", no copy asks, and nothing is tried from outside. It becomes true together with
    /// the iPhone's key and the way in.
    static let isBuilt = false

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
    var until: Date?
    var address: String?
    var port: Int?
    var heard: Date
    /// A try from outside had no answer since then.
    var unanswered: Date?

    /// The field `away` of the PC's answer. Nil: a Companion that has no Away. What doesn't fit is left out.
    init?(_ field: Any?, now: Date = Date()) {
        guard let o = field as? [String: Any], let allowed = o["allowed"] as? Bool else { return nil }
        self.allowed = allowed
        heard = now
        guard allowed else { return }
        if o["open"] as? Bool == true, let left = Self.number(o["left"], 1...7 * 24 * 3600) { until = now.addingTimeInterval(TimeInterval(left)) }
        port = Self.number(o["port"], 1024...65535)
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
        guard let old, allowed == old.allowed, address == old.address, port == old.port, old.unanswered == nil,
              heard.timeIntervalSince(old.heard) < 60 else { return false }
        switch (until, old.until) {
        case (nil, nil): return true
        case let (new?, last?): return abs(new.timeIntervalSince(last)) < 5
        default: return false
        }
    }
}

/// The row Away on the page of a PC: a line, and one word at the right.
enum AwayRow: Equatable {
    case comes, older, notSetUp, closed, open(Date), inUse(Date?), unanswered

    /// `inUse`: something of this PC runs over Away now.
    init(_ away: PCAway?, inUse: Bool, built: Bool = Away.isBuilt, now: Date = Date()) {
        guard built else { self = .comes; return }
        guard let away else { self = .older; return }
        let until = away.isOpen(now: now) ? away.until : nil
        if inUse { self = .inUse(until) }
        else if !away.allowed { self = .notSetUp }
        else if away.unanswered != nil, until != nil { self = .unanswered }
        else { self = until.map(AwayRow.open) ?? .closed }
    }

    func words(now: Date = Date()) -> String {
        switch self {
        case .comes: return "Comes with Build 86"
        case .older: return "Update NewExplorer Companion on this PC"
        case .notSetUp: return "Reach this PC from outside"
        case .closed: return "You open it on the PC"
        case let .open(until): return "Until " + Away.time(until, now: now)
        case let .inUse(until): return until.map { "Until " + Away.time($0, now: now) } ?? "Its time is over"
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

    init(began: String?) { self.began = began }

    var state: State { lock.withLock { now } }
    /// The copy stands still because of the question or its answer.
    var isWaiting: Bool { lock.withLock { stuck && now != .goesOn } }
    var isAsking: Bool { lock.withLock { stuck && now == .asked } }

    /// Nothing at home answers, and the PC can be reached from outside. True: the copy may go there.
    func mayGoOn() -> Bool {
        lock.withLock {
            stuck = true
            if now == .notAsked { now = .asked }
            return now == .goesOn
        }
    }

    func answer(goOn: Bool) { lock.withLock { now = goOn ? .goesOn : .waits } }

    /// A way answers again, or the wait has ended. A question that nobody has answered comes again the next time.
    func isOver() {
        lock.withLock {
            stuck = false
            if now == .asked { now = .notAsked }
        }
    }
}

/// The words of the question and of the bar.
enum AwayWords {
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

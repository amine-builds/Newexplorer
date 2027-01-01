import Combine
import Foundation

// Build 85: text and links between this iPhone and a PC. Nothing goes by itself: each text has a number, and goes only to a PC that has the word
// for it. Build 87: the last ten in each direction stay for one hour, only in memory, and never in the log or in the report.

enum PassedText {
    static let mostCharacters = 100_000
    /// UTF-8 needs up to four bytes for a character.
    static let mostBytes = mostCharacters * 4
    static let header = "X-NX-Item"

    /// 32 letters and digits, new for each text. A second try of the same text keeps it, so the other side takes it only once.
    static func newNumber() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    static func number(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), (16...64).contains(raw.count),
              raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return raw
    }

    enum Wrong: String, Equatable { case empty, tooLong = "too_long" }

    /// What may go: some text, and not too much of it.
    static func check(_ text: String) -> Wrong? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .empty }
        return text.count > mostCharacters ? .tooLong : nil
    }

    /// What the page says about the PC's answer. Nil: it has arrived.
    static func words(status: Int, error: String?, pc: String) -> String? {
        switch (status, error) {
        case (200...299, _): return nil
        case (403, _): return "\(pc) doesn't take text from this iPhone yet. Turn on Text in both directions there, in NewExplorer under My devices."
        case (413, _), (_, "too_long"): return "This text is too long. Up to 100,000 characters can be sent."
        case (_, "empty"): return "There is no text to send."
        case (404, _), (405, _): return "Update NewExplorer Companion on \(pc) to send it text."
        default: return "The text didn't arrive. Try again."
        }
    }
}

/// What is written on the page Send text. While a text is on its way it can't be changed: the page closes when it has arrived, and a newer
/// text would be gone with it.
struct TextDraft: Equatable {
    private(set) var text = ""
    /// A second try of the same text keeps it, so the PC shows it only once.
    private(set) var number = PassedText.newNumber()
    var isOnItsWay = false

    /// False when nothing was changed.
    mutating func write(_ new: String) -> Bool {
        guard !isOnItsWay, new != text else { return false }
        text = new
        number = PassedText.newNumber()
        return true
    }
}

/// The last texts of both directions, the newest first.
@MainActor
final class TextsFromPCs: ObservableObject {
    struct Item: Equatable, Identifiable {
        let id: String
        let text: String
        let at: Date
        /// The PC's certificate.
        let pc: String
        /// This iPhone has sent it.
        let isMine: Bool
        /// It has come, and nobody has opened it or copied it.
        var isNew: Bool
    }
    static let shared = TextsFromPCs()
    static let lasts: TimeInterval = 60 * 60
    /// In each direction, for all PCs together.
    static let most = 10

    @Published private(set) var list: [Item] = []
    /// The newest one that each PC has sent, until somebody has copied or seen it. Then no older one takes its place: it is in the list.
    var items: [String: Item] {
        Dictionary(list.filter { !$0.isMine }.map { ($0.pc, $0) }, uniquingKeysWith: { first, _ in first }).filter(\.value.isNew)
    }
    var hasNews: Bool { list.contains(where: \.isNew) }
    /// The numbers of the last ones, so that a second try of the PC doesn't bring a text back that was cleared already.
    private var known: [String] = []
    private var clock: Task<Void, Never>?

    /// False: this number was here before. The PC gets a yes all the same, because its text has arrived.
    @discardableResult
    func receive(_ id: String, text: String, from fingerprint: String, now: Date = Date()) -> Bool {
        guard !known.contains(id) else { return false }
        known = known.suffix(31) + [id]
        add(Item(id: id, text: text, at: now, pc: fingerprint, isMine: false, isNew: true))
        return true
    }

    /// This text has arrived on the PC.
    func sent(_ id: String, text: String, to fingerprint: String, now: Date = Date()) {
        guard !list.contains(where: { $0.id == id }) else { return }
        add(Item(id: id, text: text, at: now, pc: fingerprint, isMine: true, isNew: false))
    }

    private func add(_ item: Item) {
        let all = [item] + list
        list = all.filter { one in all.filter { $0.isMine == one.isMine }.prefix(Self.most).contains(one) }
        watch()
    }

    /// After Copy, or when its bar was closed. It stays in the list.
    func taken(_ id: String) {
        if let i = list.firstIndex(where: { $0.id == id && $0.isNew }) { list[i].isNew = false }
    }
    /// The page with the texts is open.
    func seen() {
        if hasNews { list = list.map { var one = $0; one.isNew = false; return one } }
    }

    /// "Clear". Gone at once, in both directions.
    func clear() { if !list.isEmpty { list = [] } }

    func expire(now: Date = Date()) {
        let left = list.filter { now.timeIntervalSince($0.at) < Self.lasts && now >= $0.at.addingTimeInterval(-60) }
        if left.count != list.count { list = left }
    }

    /// Only of PCs that are still trusted and connected.
    func keep(_ fingerprints: Set<String>) {
        let left = list.filter { fingerprints.contains($0.pc) }
        if left.count != list.count { list = left }
    }

    private func watch() {
        guard clock == nil else { return }
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self else { return }
                self.expire()
                if self.list.isEmpty { self.clock = nil; return }
            }
        }
    }
}

/// Which PC a text goes to.
enum TextTarget {
    /// `here`: the PCs that can take one now. `asked`: the one from whose page somebody came. One alone is chosen already, with several somebody
    /// chooses. Nil: nobody has chosen, or the chosen one has gone. Then no other one takes its place by itself.
    static func chosen(_ now: String?, asked: String?, here: [String]) -> String? {
        if let now { return here.contains(now) ? now : nil }
        if let asked { return here.contains(asked) ? asked : nil }
        return here.count == 1 ? here[0] : nil
    }
}

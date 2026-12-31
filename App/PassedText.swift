import Combine
import Foundation

// Build 85: text and links between this iPhone and a PC. Nothing goes by itself: one item in each direction, each with a number, and
// only for a PC that has the word for it. It lives only in memory, for ten minutes at most, and never in the log or in the report.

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

/// The text that a PC sent, until it is copied, ten minutes have passed or the trust ends.
@MainActor
final class TextsFromPCs: ObservableObject {
    struct Item: Equatable, Identifiable {
        let id: String
        let text: String
        let at: Date
    }
    static let shared = TextsFromPCs()
    static let lasts: TimeInterval = 10 * 60

    /// By the PC's certificate. A newer text takes the place of the one before.
    @Published private(set) var items: [String: Item] = [:]
    /// The numbers of the last ones, so that a second try of the PC doesn't bring a text back that was copied already.
    private var known: [String] = []
    private var clock: Task<Void, Never>?

    /// False: this number was here before. The PC gets a yes all the same, because its text has arrived.
    @discardableResult
    func receive(_ id: String, text: String, from fingerprint: String, now: Date = Date()) -> Bool {
        guard !known.contains(id) else { return false }
        known = known.suffix(31) + [id]
        items[fingerprint] = Item(id: id, text: text, at: now)
        watch()
        return true
    }

    /// After Copy.
    func taken(_ id: String) { items = items.filter { $0.value.id != id } }

    func expire(now: Date = Date()) {
        let left = items.filter { now.timeIntervalSince($0.value.at) < Self.lasts && now >= $0.value.at.addingTimeInterval(-60) }
        if left.count != items.count { items = left }
    }

    /// Only of PCs that may still send some.
    func keep(_ fingerprints: Set<String>) {
        let left = items.filter { fingerprints.contains($0.key) }
        if left.count != items.count { items = left }
    }

    private func watch() {
        guard clock == nil else { return }
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self else { return }
                self.expire()
                if self.items.isEmpty { self.clock = nil; return }
            }
        }
    }
}

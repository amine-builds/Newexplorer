import Foundation

// Build 87: the folders of a PC that this iPhone may open, and what it may do in each. The PC decides (rules.rs in the Companion) and says
// it with its answers. The app only shows what it allows, so nothing here is a lock.

/// Each one holds the ones before it.
enum PCLevel: String, Codable, Comparable, Sendable {
    case nothing, look, add, all

    /// A word that this version doesn't know gives no more than looking.
    static func read(_ word: String?) -> PCLevel? { word.map { PCLevel(rawValue: $0) ?? .look } }
    init(from decoder: Decoder) throws { self = PCLevel.read(try decoder.singleValueContainer().decode(String.self)) ?? .look }

    private var rank: Int { [.nothing, .look, .add, .all].firstIndex(of: self) ?? 0 }
    static func < (a: PCLevel, b: PCLevel) -> Bool { a.rank < b.rank }

    /// The same as in the PC's window.
    var title: String {
        switch self {
        case .nothing: return "Closed"
        case .look: return "Look and copy"
        case .add: return "Also add"
        case .all: return "Everything"
        }
    }
}

/// One folder of a PC, as the PC names it. `level`: at home.
struct PCPlace: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let level: PCLevel

    /// The PC's word for its shared folder.
    static let shared = "shared"
    /// In keys of folders that the app remembers. The shared folder has none, so what was remembered before Build 87 still counts.
    static func tag(_ id: String?) -> String { id.map { $0 == shared ? "" : "#" + $0 } ?? "" }

    /// The page of a PC shows them, unless everything is as it was before Build 87.
    static func areWorthShowing(_ places: [PCPlace]?) -> Bool {
        guard let places else { return false }
        return places.count != 1 || places[0].level < .all
    }
    /// The menus ask which one only when there is a choice.
    static func toChoose(_ places: [PCPlace]?) -> [PCPlace] { places.flatMap { $0.count > 1 ? $0 : nil } ?? [] }
}

/// What a folder of a PC allows on the way that is in use (`level`) and at home.
struct PCRules: Equatable, Sendable {
    var level = PCLevel.all
    var home = PCLevel.all

    /// A Companion of before Build 87 says nothing. At home it allowed everything, and from outside no change.
    static func before87(_ link: CompanionLink) -> PCRules { PCRules(level: link == .away ? .add : .all) }

    /// Why something that needs this level can't be done. Nil: it can.
    func whyNot(_ needs: PCLevel) -> String? {
        if level >= needs { return nil }
        if home >= needs { return AwayWords.onlyLooks }
        return switch level {
        case .add: PCWords.adds
        case .look: PCWords.looks
        default: PCWords.closed
        }
    }
}

enum PCWords {
    /// The PC says the same (`refuse_place` in server.rs), with "device" for the iPhone.
    static let looks = "In this folder of the PC, this iPhone may only look and copy."
    static let adds = "In this folder of the PC, this iPhone may look, copy and add. What is there already stays as it is."
    static let closed = "This PC doesn’t open this folder for this iPhone any more."
    static let gone = "This folder isn’t on the PC now. Its drive may not be connected, or it was moved or deleted."
    static let another = "On the PC this is another folder now than the one that was saved, or its drive isn’t connected. Choose a folder again from the location menu."
    static let notSaved = "The PC of this folder isn’t saved on this iPhone any more. Add it again, or choose another folder."
    static let onlyAddress = "The folder that was open here was saved with an address only, and that can be another PC now. Choose it again from the location menu."
    static let askWhich = "It was saved with an address only, and that can be another PC now. The app remembers your answer."
    /// The PC has answered and doesn't open this folder, so no other way to it helps.
    static func isAboutAFolder(_ error: Error) -> Bool { (error as? ExplorerError)?.errorDescription.map([closed, gone, another, notSaved].contains) ?? false }
    static let changeIt = "You change it on the PC, in My devices."
}

extension Location {
    /// What may be done in this folder, as far as somebody else decides it.
    var allows: PCLevel {
        if case let .webdav(session, _) = self { return session.rules.level }
        return .all
    }
    func whyNot(_ needs: PCLevel) -> String? {
        if case let .webdav(session, _) = self { return session.rules.whyNot(needs) }
        return nil
    }
}

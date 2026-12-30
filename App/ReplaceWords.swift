import Foundation

/// Build 84: what the app says about a Replace on a server, all in one place.
enum ReplaceWords {
    /// Nothing was replaced. `wasAsked`: something was there, and the person had tapped Replace. `server`: its own words for its no.
    static func stopped(_ name: String, _ end: ReplaceEnd, wasAsked: Bool, server: String?) -> String {
        let first: String
        switch (end.how, wasAsked) {
        case (.changedMeanwhile, true): first = "“\(name)” was changed on the server meanwhile, so it wasn’t replaced."
        case (.changedMeanwhile, false): first = "“\(name)” already exists on the server."
        case (_, true): first = "The server didn’t let “\(name)” be replaced."
        case (_, false): first = "The server didn’t take the name “\(name)”."
        }
        let words = end.how == .refused ? server?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : ""
        return ([first, words] + names(end, of: name)).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Where the old one and the new one are now, when it isn't where one would look for them.
    static func names(_ end: ReplaceEnd, of name: String) -> [String] {
        var lines: [String] = []
        if end.parts.count > 1 {
            lines.append("The server has moved only a part of “\(name)”. Its contents are in “\(end.parts[0])” and in “\(end.parts[1])”. Check both before you delete either.")
        }
        if let old = end.old { lines.append("The old one is “\(old)”.") }
        if let new = end.new { lines.append("The new one is “\(new)”.") }
        return lines
    }

    /// The answer to the deletion of a move's original is missing.
    static func originalMayStay(_ name: String) -> String {
        "Copied, but the server didn’t confirm that the original “\(name)” was deleted. It may still be there."
    }

    static func cantLook(_ name: String) -> String {
        "The server didn’t say what “\(name)” is now, so it wasn’t replaced."
    }

    /// An older Companion can't check a version.
    static func needsUpdate(_ name: String) -> String {
        "Replace is off because NewExplorer on the PC needs an update before it can check that “\(name)” hasn’t changed."
    }

    // MARK: Names

    static let hiddenName = "Names that begin with “.NX-” belong to NewExplorer. Please choose another one."

    // MARK: A single rename

    static func renameRefused(_ name: String) -> String { "The server didn’t let “\(name)” be renamed." }
    static func renameNotSure(_ name: String) -> String {
        "The server didn’t confirm the new name of “\(name)”. Open the folder again to see which name it has."
    }
    static func renameNotDone(_ name: String) -> String {
        "The server didn’t confirm the new name of “\(name)”. At the moment it still has the old one."
    }
    static func renameInPart(_ old: String, _ new: String) -> String {
        "The server has moved only a part of “\(old)”. Its contents are in “\(old)” and in “\(new)”. Check both before you delete either."
    }
    static func renameShowsNeither(_ old: String, _ new: String) -> String {
        "The server didn’t confirm the new name of “\(old)”. At the moment it shows neither “\(old)” nor “\(new)”. Open the folder again in a moment."
    }
    /// The PC has refused a rename that was meant for its last run.
    static let renameRestarted = "NewExplorer Companion was closed or restarted on the PC, so nothing was renamed. Try again."

    // MARK: The person's own Delete on a network drive

    static func stillThere(_ name: String, inPart: Bool) -> String {
        inPart ? "The server has deleted only a part of “\(name)”. The rest is still there."
            : "The server didn’t confirm that “\(name)” was deleted. At the moment it’s still there."
    }

    static func deleteStopped(_ name: String, _ end: ServerDeletion) -> String {
        switch end {
        case .changed: return "“\(name)” was changed on the server meanwhile, so it wasn’t deleted."
        case .noAnswer: return "The server didn’t confirm that “\(name)” was deleted. It may still be there."
        default: return "The server didn’t let “\(name)” be deleted. A program may have it open, or you may not have the right to delete it."
        }
    }
}

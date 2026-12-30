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

    // MARK: A single rename

    static func renameRefused(_ name: String) -> String { "The server didn’t let “\(name)” be renamed." }
    static func renameNotSure(_ name: String) -> String {
        "The server didn’t confirm the new name of “\(name)”. Open the folder again to see which name it has."
    }

    // MARK: The person's own Delete of a file on a network drive

    static func deleteStopped(_ name: String, _ end: ServerDeletion) -> String {
        switch end {
        case .changed: return "“\(name)” was changed on the server meanwhile, so it wasn’t deleted."
        case .noAnswer: return "The server didn’t confirm that “\(name)” was deleted. It may still be there."
        default: return "The server didn’t let “\(name)” be deleted. A program may have it open, or you may not have the right to delete it."
        }
    }
}

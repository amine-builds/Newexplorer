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
            lines.append(inPart(name, end.parts[0], end.parts[1]))
        }
        if let old = end.old { lines.append("The old one is “\(old)”.") }
        if let new = end.new { lines.append("The new one is “\(new)”.") }
        return lines
    }

    /// The transfer was stopped in the middle of the steps, and the end isn't known yet. The app's own notice says it (`late`).
    static func goesOn(_ name: String) -> String {
        "“\(name)” was already on its way when the transfer was stopped. NewExplorer tells you how it ended when the server answers. Until then, check both locations before you try again."
    }

    /// The answer to the deletion of a move's original is missing.
    static func originalMayStay(_ name: String) -> String {
        "Copied, but the server didn’t confirm that the original “\(name)” was deleted. It may still be there."
    }

    /// Parts of an unfinished copy are in that folder, and what the app knows about them has to go along.
    static func cantRemember(_ name: String) -> String {
        "This iPhone couldn’t save what NewExplorer has to remember about “\(name)”, so nothing was renamed or moved. Free some space, then try again."
    }

    static func cantLook(_ name: String) -> String {
        "The server didn’t say what “\(name)” is now, so it wasn’t replaced."
    }

    /// An older Companion can't check a version.
    static func needsUpdate(_ name: String) -> String {
        "Replace is off because NewExplorer on the PC needs an update before it can check that “\(name)” hasn’t changed."
    }

    // MARK: The question

    /// An old folder on a server always stays. `name`: the wanted name.
    static func folderQuestion(_ name: String) -> String {
        // Its visible name has no dot at the start (`ServerNames.visible`).
        let own = String(name.drop { $0 == "." || $0 == " " })
        return "Replace puts the new folder in its place. The old one stays beside it as “\(own.isEmpty ? "Old folder" : own) (replaced …)” until you delete it."
    }

    // MARK: The end of a copy

    /// For the line at the end: the old folders that have stayed, as the question has said it.
    static func oldFolders(_ ends: [ReplaceEnd]) -> String? {
        let names = ends.filter { $0.how == .done && $0.oldStays == .folder }.compactMap(\.old)
        return names.count > 1 ? "\(names.count) old folders kept" : names.first.map { "old folder kept as “\($0)”" }
    }

    /// What else the person has to know then. Nil when the line at the end says it all.
    static func atTheEnd(_ name: String, _ end: ReplaceEnd) -> String? {
        if end.how == .done { return end.oldStays == .folder ? nil : end.old.map { oldFile(name, $0, end.oldStays) } }
        // Everything had arrived, and then the transfer was stopped.
        if end.how == .stopped { return end.new.map { "The transfer was stopped, so “\(name)” wasn’t replaced. The new one is “\($0)”." } }
        // The upload has failed, or somebody has stopped it. Its own words don't know the name.
        return end.new.map { "“\(name)” may not be complete. What has arrived is “\($0)”." }
    }

    /// A single old file that had to stay.
    private static func oldFile(_ name: String, _ old: String, _ why: ReplaceEnd.Why?) -> String {
        switch why {
        case .changed: return "“\(name)” was changed on the server meanwhile. The old one is kept as “\(old)”."
        case .untold: return "The server can’t show whether the old “\(name)” is unchanged, so it is kept as “\(old)”."
        case .refused: return "The server didn’t let the old “\(name)” be deleted, so it is kept as “\(old)”."
        case .folder, nil: return "The old “\(name)” is kept as “\(old)”."
        }
    }

    /// Several of them in one message: the first three in full.
    static func together(_ words: [String]) -> String? {
        guard !words.isEmpty else { return nil }
        let more = words.count - 3
        return (words.prefix(3) + (more > 0 ? ["That happened to \(more) more. Their names in the folder say it."] : [])).joined(separator: "\n")
    }

    // MARK: The notice after a clean-up

    /// `folder`: nil at the top of a server.
    static func cleanedUp(_ notice: ReplaceNotice, in folder: String?) -> String {
        if notice.isLate == true { return late(notice, in: folder) }
        if notice.parts.count > 1 { return inPart(notice.name, notice.parts[0], notice.parts[1]) }
        // Nobody was there any more to hear how it has ended.
        if notice.isDone == true, let old = notice.old, notice.new.isEmpty { return oldFile(notice.name, old, notice.oldStays) }
        let place = folder.map { " “\($0)”" }
        let first = notice.old == nil ? "A copy\(place.map { " into" + $0 } ?? "") was interrupted."
            : "A Replace\(place.map { " in" + $0 } ?? "") was interrupted."
        let new = notice.new.map { "“\($0)”" }.joined(separator: " and ")
        let isOne = notice.new.count == 1
        switch (notice.old, notice.new.isEmpty) {
        case let (old?, true): return "\(first) The old one is “\(old)”."
        case let (old?, false): return "\(first) The old one is “\(old)”, the new \(isOne ? "one is" : "ones are") \(new)."
        case (nil, true): return first
        case (nil, false): return "\(first) The new \(isOne ? "one is" : "ones are") \(new)."
        }
    }

    /// What has become of something that was on its way when the transfer was stopped.
    private static func late(_ notice: ReplaceNotice, in folder: String?) -> String {
        let end: String
        switch notice.isDone {
        case true?: end = "It has arrived\(folder.map { " in “\($0)”" } ?? "")."
        case false?: end = "The server didn’t take it, and nothing was replaced."
        case nil: end = "The server didn’t confirm how it ended. Check both locations before you try again."
        }
        let left: [String]
        if notice.isDone == true, let old = notice.old { left = [oldFile(notice.name, old, notice.oldStays)] } else {
            left = names(ReplaceEnd(how: .notSure, old: notice.old, new: notice.new.first, parts: notice.parts), of: notice.name)
        }
        return (["“\(notice.name)” was already on its way when the transfer was stopped.", end] + left).joined(separator: " ")
    }

    /// What a record of an older version has left hidden.
    static func recovered(_ name: String, as visible: String) -> String {
        "A change to “\(name)” was interrupted. One version of it is kept as “\(visible)”."
    }

    private static func inPart(_ name: String, _ first: String, _ second: String) -> String {
        "The server has moved only a part of “\(name)”. Its contents are in “\(first)” and in “\(second)”. Check both before you delete either."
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
    static func renameInPart(_ old: String, _ new: String) -> String { inPart(old, old, new) }
    static func renameShowsNeither(_ old: String, _ new: String) -> String {
        "The server didn’t confirm the new name of “\(old)”. At the moment it shows neither “\(old)” nor “\(new)”. Open the folder again in a moment."
    }
    /// The person renames or moves a folder on a server while a copy into it goes on.
    static func isAtWork(_ name: String) -> String {
        "NewExplorer is still at work in “\(name)”. Rename or move it when that has ended."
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

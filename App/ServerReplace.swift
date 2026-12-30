import Foundation

// Build 84: the end of a Replace on a server, for SMB, SFTP, other WebDAV servers and the PC. One piece of code for all of them:
//
//  1. The new one arrives under a hidden name. (In a move inside the server it stays at its source until step 4.)
//  2. A look: is the old one still the one from the question? If not, nothing is replaced.
//  3. The old one makes room: a folder gets a visible name, a single file a hidden one. A second look shows what has made room.
//  4. The new one gets the name.
//  5. An old folder stays for good. A single old file is deleted, when a look shows that it is still the one from the question.
//
// After every answer that isn't a clear yes, the app looks first and asks two questions, each one for itself: may the old one
// have its name back, and is the new one still hidden? Nothing is overwritten, nothing is sent a second time, and no function
// here deletes a folder. This file knows no server: it talks to one through `ServerPlace`, so every order of answers, of changes
// by somebody else and of ends of the app can be played through in `Tests/ServerReplaceTests.swift`.

// MARK: - What a server tells

enum ServerKind: Sendable { case smb, sftp, webdav }

/// Everything that a server tells about one name.
struct ServerLook: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case file, folder, link }
    var kind: Kind
    var size: Int64?
    /// Seconds since 1970, with the same digits as in the server's list.
    var date: Double?
    /// SMB: the number of this very file or folder.
    var number: UInt64?
    /// WebDAV: a strong version (`getetag`). A weak one counts as none.
    var version: String?

    init(kind: Kind, size: Int64? = nil, date: Double? = nil, number: UInt64? = nil, version: String? = nil) {
        self.kind = kind
        self.size = size
        self.date = date
        self.number = number
        self.version = version
    }

    /// Is this still the thing that `then` describes? For a file kind, size, date and version have to be the same. A folder is
    /// never deleted, so for it the kind is enough. The number doesn't count: on disks with FAT and exFAT a file gets another one
    /// with a rename, or when the server has forgotten it for a while. It is only for the deletion, from the look right before it.
    /// `renamed`: some WebDAV servers name a new version after a rename, and that alone is no difference here.
    func isSame(as then: ServerLook, renamed: Bool = false) -> Bool {
        guard kind == then.kind, kind != .link else { return false }
        if kind == .folder { return true }
        return size == then.size && date == then.date && (renamed || version == then.version)
    }

    /// Both looks name a version, and it isn't the same one. For a folder at its own place: after a rename a version proves nothing.
    func hasAnotherVersion(than then: ServerLook) -> Bool { version != nil && then.version != nil && version != then.version }

    /// Without a real size and a real date nobody can say that a file is unchanged.
    var isTold: Bool { kind == .file && size != nil && date != nil }

    /// For "Replace all": completely the same as at the tap, and the server has told enough to say so. A folder has no size of its own.
    /// The number doesn't count, see above.
    func isCertainlySame(as then: ServerLook) -> Bool {
        guard date != nil, isTold || kind == .folder else { return false }
        return kind == then.kind && size == then.size && date == then.date && version == then.version
    }
}

/// "No answer" is a case of its own and never becomes a "no": the server may have done it, or may still do it.
enum ServerSight: Equatable, Sendable { case nothing, thing(ServerLook), noAnswer }
enum ServerAnswer: Equatable, Sendable {
    case done
    /// A clear no: nothing has changed.
    case refused
    /// Lost, "will be done later" (202), or done only in part (207).
    case noAnswer(inPart: Bool)
}
enum ServerDeletion: Equatable, Sendable { case deleted, changed, refused, gone, noAnswer }

/// A name in the folder where something is replaced, or a whole path for the source of a move inside the server.
enum ServerName: Hashable, Sendable {
    case here(String), path(String)
    var last: String {
        switch self {
        case let .here(name): return name
        case let .path(path): return path.split(separator: "/").last.map(String.init) ?? path
        }
    }
}

/// One folder on a server. Each request goes out once and is never sent again by itself.
/// A function throws only when the app ends in the middle (in tests): then nothing more happens.
protocol ServerPlace: Sendable {
    var kind: ServerKind { get }
    /// `Photos` and `photos` are the same name there.
    var ignoresCase: Bool { get }
    /// A look at one name itself, not at what a link leads to.
    func look(at name: ServerName) async throws -> ServerSight
    /// Without overwriting anything.
    func rename(_ from: ServerName, to name: String) async throws -> ServerAnswer
    /// One file, and only the one that `seen` describes: it compares once more. Never a folder.
    func delete(_ name: String, like seen: ServerLook) async throws -> ServerDeletion
}

extension ServerPlace {
    /// The deletion of a server that knows only names (SFTP, WebDAV): a last look, and then `send`, once.
    func deleteAfterLook(_ name: String, like seen: ServerLook, send: () async throws -> ServerAnswer) async throws -> ServerDeletion {
        switch try await look(at: .here(name)) {
        case .noAnswer: return .noAnswer
        case .nothing: return .gone
        case let .thing(now): guard now.kind == .file, now.isSame(as: seen) else { return .changed }
        }
        switch try await send() {
        case .done: return .deleted
        case .refused: return .refused
        case .noAnswer: return .noAnswer
        }
    }
}

// MARK: - The record

/// One Replace, or one arrival of something new, saved before each step that changes something.
struct ReplaceRecord: Codable, Equatable, Sendable {
    enum State: Codable, Equatable, Sendable {
        case open
        /// Nothing is hidden any more as far as the app has seen. It still looks for its hidden names until 30 days are over.
        case watching(since: Date)
        case done
    }

    /// The name that the new one gets.
    let name: String
    /// The old one's name exactly as the server has listed it, with its capital letters.
    let oldName: String
    /// What the question was about. Nil when nothing was there: then nothing is replaced.
    private(set) var asked: ServerLook?
    /// The new one's hidden name. Nil in a move inside the server.
    let hidden: String?
    /// The new one's path in a move inside the server. Build 85: it goes along when a folder around it is renamed.
    var source: String?

    /// The bytes that the upload has sent, and whether that was everything. Without a clear no to the last part the server may
    /// have got all of it, also when the answer is missing.
    var sent: Int64 = 0
    var allSent = false
    /// A clear yes came to every part.
    var complete: Bool
    /// Where step 3 has put the old one.
    var aside: String?
    /// The open records of the files in an old folder have moved to `aside`. What stands under the wanted name now belongs to the new one.
    var filesAreAside: Bool?
    /// Every visible name that a later look has given to the old one, and to the new one.
    var shown: [String] = []
    var given: [String] = []
    var deletionSent = false
    /// When the last answer got lost.
    var lostAt: Date?
    /// A server has moved only a part of a folder: the two names where its contents are.
    var parts: [String] = []
    var state = State.open
    /// Somebody is at work with it. When a saved record says so after a start, the app has ended in the middle.
    var isRunning = true
    /// The names that the app has said last, at the end of the copy or in a notice.
    var saidOld: String?
    var saidNew: [String] = []
    /// What the person hasn't seen yet.
    var notice: ReplaceNotice?

    /// A copy: the new one arrives under `hidden`.
    static func arriving(_ name: String, replacing asked: ServerLook?, listedAs oldName: String? = nil, hidden: String) -> ReplaceRecord {
        ReplaceRecord(name: name, oldName: oldName ?? name, asked: asked, hidden: hidden, source: nil, complete: false)
    }

    /// A move inside the server: the new one is complete, at its source.
    static func moving(_ name: String, replacing asked: ServerLook?, listedAs oldName: String? = nil, from source: String) -> ReplaceRecord {
        ReplaceRecord(name: name, oldName: oldName ?? name, asked: asked, hidden: nil, source: source, complete: true)
    }

    private init(name: String, oldName: String, asked: ServerLook?, hidden: String?, source: String?, complete: Bool) {
        self.name = name
        self.oldName = oldName
        self.asked = asked
        self.hidden = hidden
        self.source = source
        self.complete = complete
    }

    static func isHidden(_ name: String) -> Bool { name.hasPrefix(".NX-") }

    /// Build 85: is there a notice about something in the folder that has arrived with this one?
    func asksForNotices(in folder: any ServerFolder, _ all: [OperationRecord]) -> Bool {
        guard let hidden else { return false }
        let places = ([hidden] + [visibleNew].compactMap { $0 }).map { folder.scope(of: .here($0)) }
        return all.contains { one in one.server?.notice != nil && places.contains { one.scope.isInside($0) } }
    }

    /// The visible name of what has arrived, as far as the app knows it.
    var visibleNew: String? { saidNew.last ?? (state == .done ? name : nil) }

    /// The hidden names that may still turn up.
    var hiddenNames: [String] { [hidden, aside].compactMap { $0 }.filter(Self.isHidden) }
    /// While the record is open these names count as taken for every other copy.
    var takenNames: [String] { state == .open ? [hidden, aside].compactMap { $0 } + shown + given : [] }

    /// The person has seen the notice. While the app only watches, the hidden names, their real name and the day stay, no more.
    mutating func seen() {
        notice = nil
        guard case .watching = state else { return }
        asked = nil
        saidOld = nil
        saidNew = []
        parts = []
        shown = []
        given = []
    }

    /// Does another open record count on this name? `ignoresCase`: on SMB and on a PC in any spelling of the letters.
    static func isTaken(_ name: String, in records: [ReplaceRecord], ignoresCase: Bool) -> Bool {
        records.contains { $0.takenNames.contains { ignoresCase ? $0.caseInsensitiveCompare(name) == .orderedSame : $0 == name } }
    }

    /// Nothing keeps this record any more.
    func isOver(at now: Date) -> Bool {
        guard notice == nil else { return false }
        switch state {
        case .open: return false
        case let .watching(since): return now.timeIntervalSince(since) > 30 * 86_400 || hiddenNames.isEmpty
        case .done: return true
        }
    }
}

/// The names after a clean-up, for the app's own notice.
struct ReplaceNotice: Codable, Equatable, Sendable {
    let name: String
    /// Nil when the app doesn't know it.
    var old: String?
    /// Almost always one. A piece of an upload that comes late can lie beside the rest.
    var new: [String] = []
    /// The server has moved only a part of a folder.
    var parts: [String] = []
    /// The Replace itself has worked, and only the words at its end have reached nobody.
    var isDone: Bool?
    var oldStays: ReplaceEnd.Why?
    /// It was already on its way when the transfer was stopped, and only now the end is known. `isDone` is false after a clear no.
    var isLate: Bool?
}

/// How a Replace has ended, for the words at the end of the copy.
struct ReplaceEnd: Equatable, Sendable {
    enum How: Equatable, Sendable {
        case done
        /// The old one isn't the one from the question any more: nothing is replaced.
        case changedMeanwhile
        /// A clear no from the server: nothing is replaced.
        case refused
        /// The upload has failed, and nothing was replaced.
        case notArrived
        /// The transfer was stopped before anything had changed: nothing is replaced.
        case stopped
        /// An answer is missing.
        case notSure
    }
    enum Why: String, Codable, Sendable {
        /// An old folder always stays.
        case folder
        case changed
        /// The server can't show whether it is unchanged.
        case untold
        /// The server has refused to delete it.
        case refused
    }
    var how: How
    /// The visible name of an old one that has stayed. Nil when it is gone, or when it has its own name.
    var old: String?
    var oldStays: Why?
    /// The new one's name when it isn't the wanted one.
    var new: String?
    /// The server has moved only a part of a folder: the two names where its contents are.
    var parts: [String] = []
}

// MARK: - The steps

struct ServerReplace: Sendable {
    private(set) var record: ReplaceRecord
    let place: any ServerPlace
    /// Handed in, so that a test can let ten minutes pass.
    var clock: @Sendable () -> Date = { Date() }
    /// Names in the other open records.
    var taken: @Sendable (String) -> Bool = { _ in false }
    /// The copy has just made this folder itself. So nothing can have the name yet, and nobody has to look.
    var inNewFolder = false
    /// Asked once, before the first request that changes something. False: the transfer was stopped, so nothing begins any more.
    /// With `true` it goes on in any case.
    var mayBegin: @Sendable (_ inAnyCase: Bool) -> Bool = { _ in true }
    /// The open records of the files in a folder go along with it, from one name here to another. Doing it twice changes nothing.
    var follow: @Sendable (_ from: String, _ to: String) -> Void = { _, _ in }
    var save: @Sendable (ReplaceRecord) throws -> Void

    /// For so long the server can still carry out a request whose answer got lost.
    static let patience: TimeInterval = 600

    private enum Stop: NXOwnError {
        var nxWord: String { "replace" }
        case refused
        case changed
        case noAnswer
        case stopped
    }

    init(_ record: ReplaceRecord, at place: any ServerPlace, clock: @escaping @Sendable () -> Date = { Date() },
         taken: @escaping @Sendable (String) -> Bool = { _ in false }, inNewFolder: Bool = false,
         follow: @escaping @Sendable (String, String) -> Void = { _, _ in },
         save: @escaping @Sendable (ReplaceRecord) throws -> Void) {
        self.record = record
        self.place = place
        self.clock = clock
        self.taken = taken
        self.inNewFolder = inNewFolder
        self.follow = follow
        self.save = save
    }

    /// The upload has failed. `sent`: how many bytes have gone out. `all`: that was everything. `refused`: a clear no to the last
    /// one, so the server certainly hasn't got everything.
    mutating func notArrived(sent: Int64, all: Bool, refused: Bool) async throws -> ReplaceEnd {
        record.sent = sent
        record.allSent = all && !refused
        return try await end(refused ? .notArrived : .notSure)
    }

    /// The new one is there: in a copy the server has said a clear yes to every part. Steps 2 to 5.
    mutating func run() async throws -> ReplaceEnd {
        record.complete = true
        var replaced = false
        var stays: ReplaceEnd.Why?
        do {
            try saved()
            guard let asked = record.asked else {
                // A copy has everything there already and takes nobody's place. So it gets its name, also after Stop.
                let isCopy = record.hidden != nil
                if isCopy { _ = mayBegin(true) }
                // Nothing was there, and nothing may be there now.
                if !inNewFolder { guard try await look(record.name) == nil else { throw Stop.changed } }
                guard isCopy || mayBegin(false) else { throw Stop.stopped }
                try await rename(newOne, to: record.name)
                return finished(ReplaceEnd(how: .done))
            }
            // 2  Is the old one still the one from the question?
            guard let now = try await look(record.oldName), now.isSame(as: asked), !now.hasAnotherVersion(than: asked) else { throw Stop.changed }
            // 3  It makes room. The record knows the name before.
            let aside = asked.kind == .folder
                ? try await freeName { ServerNames.visible(record.oldName, isFolder: true, .replaced, at: clock(), number: $0) }
                : ServerNames.hiddenOld()
            record.aside = aside
            try saved()
            do {
                guard mayBegin(false) else { throw Stop.stopped }
                try await rename(.here(record.oldName), to: aside)
            } catch let stop as Stop where stop == .stopped || stop == .refused {
                // Nothing has moved. What gets this name now belongs to somebody else.
                record.aside = nil
                throw stop
            }
            //    What has made room? Only when it is the one from the question, the new one gets the name.
            guard let seen = try await look(aside), seen.isSame(as: asked, renamed: place.kind == .webdav) else { throw Stop.changed }
            // 4  The new one gets the name. Before that the records of the files in the old folder leave it.
            if asked.kind == .folder {
                filesGoAlong(to: aside)
                try saved()
            }
            try await rename(newOne, to: record.name)
            replaced = true
            // 5  A folder stays. A single file goes only when it is certainly the one from the question. A version that is new after
            //    the rename proves nothing.
            if asked.kind == .folder { return finished(ReplaceEnd(how: .done, old: aside, oldStays: .folder)) }
            stays = .untold
            guard asked.isTold, seen.isSame(as: asked) else { throw Stop.changed }
            record.deletionSent = true
            try saved()
            switch try await place.delete(aside, like: seen) {
            case .deleted, .gone:
                return finished(ReplaceEnd(how: .done))
            case .changed:
                record.deletionSent = false
                stays = .changed
                throw Stop.changed
            case .refused:
                stays = .refused
                throw Stop.refused
            case .noAnswer:
                stays = nil
                throw Stop.noAnswer
            }
        } catch let stop as Stop {
            switch stop {
            case .noAnswer: return try await end(.notSure)
            // Once the new one has its name, an old one that has to stay is no failure.
            case .changed: return try await end(replaced ? .done : .changedMeanwhile, stays: stays)
            case .refused: return try await end(replaced ? .done : .refused, stays: stays)
            case .stopped: return try await end(.stopped)
            }
        }
    }

    /// Each time the folder is opened, also after a restart. Deletes nothing at all. The two questions are the same.
    mutating func lookAgain() async throws {
        if record.state == .done || record.isOver(at: clock()) { return }
        // The app has ended in the middle: that counts as a lost answer.
        let ended = record.isRunning
        if ended { record.lostAt = clock() }
        let found = try await cleanUp(atOnce: false)
        let new = try await namesOfTheNewOne(found)
        let isOldNews = found.old != nil && found.old != record.saidOld
        let isNewNews = new.contains { !record.saidNew.contains($0) && ($0 != record.name || isOldNews || ended || record.given.contains($0)) }
        if isOldNews || isNewNews {
            say(found.old, new)
            record.notice = ReplaceNotice(name: record.name, old: record.saidOld, new: record.saidNew, parts: record.parts)
        }
        record.isRunning = false
        try? save(record)
    }

    /// Also when the answer to its last rename got lost. But only when nothing is left at the place that it comes from: two taken
    /// names alone prove nothing.
    private func namesOfTheNewOne(_ found: Found) async throws -> [String] {
        var new = [found.new].compactMap { $0 }
        let given = record.given.filter { $0 != found.new && $0 != found.old && !record.saidNew.contains($0) }
        let isOldAside = record.complete && found.old != nil && found.old != record.oldName
        guard !given.isEmpty || new.isEmpty && isOldAside, case .nothing = try await place.look(at: newOne) else { return new }
        for name in given { if case .thing = try await place.look(at: .here(name)) { new.append(name) } }
        if new.isEmpty, isOldAside, case .thing = try await place.look(at: .here(record.name)) { new = [record.name] }
        return new
    }

    private mutating func say(_ old: String?, _ new: [String]) {
        record.saidOld = old ?? record.saidOld
        record.saidNew += new.filter { !record.saidNew.contains($0) }
    }

    // MARK: The clean-up

    private struct Found {
        /// Where the old one is, when it isn't deleted.
        var old: String?
        /// The name that the new one has got.
        var new: String?
    }

    /// Every answer was a clear yes: the record is closed at once.
    private mutating func finished(_ end: ReplaceEnd) -> ReplaceEnd {
        record.state = .done
        record.isRunning = false
        try? save(record)
        return end
    }

    private mutating func end(_ how: ReplaceEnd.How, stays: ReplaceEnd.Why? = nil) async throws -> ReplaceEnd {
        if how == .notSure { record.lostAt = clock() }
        let found = try await cleanUp(atOnce: true)
        say(found.old, [found.new].compactMap { $0 })
        record.isRunning = false
        try? save(record)
        // The clean-up has given the new one its own name after all, with a clear yes. Then it has worked. When an old one was to make
        // room and an answer is missing, nobody can say that yet.
        var how = how, stays = stays
        if found.new == record.name, how != .notSure || record.asked == nil {
            if how == .changedMeanwhile { stays = .changed }
            how = .done
        }
        let old = found.old == record.oldName ? nil : found.old
        return ReplaceEnd(how: how, old: old, oldStays: old == nil ? nil : record.asked?.kind == .folder ? .folder : stays,
                          new: found.new == record.name ? nil : found.new, parts: record.parts)
    }

    /// Two questions, each one for itself: a no to the first one doesn't stop the second one.
    private mutating func cleanUp(atOnce: Bool) async throws -> Found {
        var found = Found(), trouble = false, watching = false
        if case .watching = record.state { watching = true }
        do {
            try await askForTheOldOne(watching: watching, &found)
            // The answer to its way back got lost, and now nothing has the other name any more: it is back.
            if found.old == nil, record.filesAreAside == true, !watching, try await look(record.oldName)?.kind == .folder { filesGoAlong(to: record.oldName) }
        } catch let stop as Stop { trouble = true; note(stop) }
        if let old = found.old { filesGoAlong(to: old) }
        do { try await askForTheNewOne(atOnce: atOnce, &found) } catch let stop as Stop { trouble = true; note(stop) }
        if trouble {
            // The next look tries again. What turns up while the app only watches opens the record again.
            record.state = .open
        } else if !watching {
            // Closed only after a look that has found nothing hidden and no old one beside a free name, and after a lost answer
            // only when the server can't carry it out any more. Even then the app watches for its hidden names.
            if let lost = record.lostAt {
                if clock().timeIntervalSince(lost) >= Self.patience { record.state = .watching(since: clock()) }
            } else {
                record.state = .done
            }
        }
        return found
    }

    /// The old folder has this name now, and the open records of the files in it follow. It is asked after each look, so it can be cut
    /// off anywhere: `filesAreAside` is saved only when all of them have moved, and before the new folder has the wanted name.
    private mutating func filesGoAlong(to name: String) {
        guard record.asked?.kind == .folder, let aside = record.aside else { return }
        if name == record.oldName {
            follow(aside, name)
            record.filesAreAside = nil
        } else if record.filesAreAside != true {
            follow(record.oldName, name)
            record.filesAreAside = true
        }
    }

    private mutating func note(_ stop: Stop) {
        if case .noAnswer = stop { record.lostAt = clock() }
    }

    /// May the old one have its name back? If not, a hidden one gets a visible name. It is never deleted here.
    private mutating func askForTheOldOne(watching: Bool, _ found: inout Found) async throws {
        for name in [record.aside].compactMap({ $0 }) + record.shown {
            let isHidden = ReplaceRecord.isHidden(name)
            if watching && !isHidden { continue }
            guard let there = try await look(name) else { continue }
            found.old = name
            // Once its deletion is on its way, it only gets a visible name.
            let isFree = record.deletionSent ? false : try await look(record.oldName) == nil
            if isFree {
                do {
                    try saved()
                    try await rename(.here(name), to: record.oldName)
                    found.old = record.oldName
                    return
                } catch Stop.refused where isHidden {}
            }
            if isHidden {
                let shown = try await freeName {
                    ServerNames.visible(record.oldName, isFolder: there.kind == .folder, .replaced, at: clock(), number: $0)
                }
                let isFirstTry = !record.shown.contains(shown)
                if isFirstTry { record.shown.append(shown) }
                try saved()
                do { try await rename(.here(name), to: shown) } catch Stop.refused {
                    // A clear no to the only try: it isn't there, and what is there belongs to somebody else.
                    if isFirstTry { record.shown.removeLast() }
                    throw Stop.refused
                }
                found.old = shown
            }
            // It stands beside a free name: the next look tries again.
            if isFree { throw Stop.refused }
            return
        }
    }

    /// Is the new one still hidden? Only the app's own unfinished file goes, right after its upload has failed, and only when the
    /// server certainly hasn't got everything. Everything else gets a visible name.
    private mutating func askForTheNewOne(atOnce: Bool, _ found: inout Found) async throws {
        guard let hidden = record.hidden, let there = try await look(hidden) else { return }
        if atOnce, !record.complete, !record.allSent, there.kind == .file, let size = there.size, size <= record.sent {
            switch try await place.delete(hidden, like: there) {
            case .deleted, .gone: return
            case .changed, .refused: throw Stop.refused
            case .noAnswer: throw Stop.noAnswer
            }
        }
        let isFolder = there.kind == .folder
        // A server may refuse the wanted name itself because it is too long. Then a short one is left.
        for short in [false, true] {
            let shown = try await freeName {
                record.complete ? ServerNames.numbered(record.name, isFolder: isFolder, $0, short: short)
                    : ServerNames.visible(record.name, isFolder: isFolder, .incomplete, at: clock(), number: $0)
            }
            let isFirstTry = !record.given.contains(shown)
            if isFirstTry { record.given.append(shown) }
            try saved()
            do {
                try await rename(.here(hidden), to: shown)
                found.new = shown
                return
            } catch Stop.refused {
                if isFirstTry { record.given.removeLast() }
                guard !short, record.complete, record.name.utf8.count > ServerNames.longest else { throw Stop.refused }
            }
        }
    }

    // MARK: Single requests

    private var newOne: ServerName { record.hidden.map { .here($0) } ?? .path(record.source ?? "") }

    private func look(_ name: String) async throws -> ServerLook? { try await look(.here(name)) }

    private func look(_ name: ServerName) async throws -> ServerLook? {
        switch try await place.look(at: name) {
        case .nothing: return nil
        case let .thing(look): return look
        case .noAnswer: throw Stop.noAnswer
        }
    }

    private mutating func rename(_ from: ServerName, to name: String) async throws {
        switch try await place.rename(from, to: name) {
        case .done:
            // A part that lay under a hidden name has a visible one now.
            if case let .here(old) = from, let i = record.parts.firstIndex(of: old) { record.parts[i] = name }
        case .refused: throw Stop.refused
        case let .noAnswer(inPart):
            if inPart {
                let old: String
                switch from { case let .here(name): old = name; case let .path(path): old = path }
                record.parts += [old, name].filter { !record.parts.contains($0) }
            }
            throw Stop.noAnswer
        }
    }

    /// Before each step that changes something. Nothing is sent when the record can't be saved.
    private mutating func saved() throws {
        record.isRunning = true
        do { try save(record) } catch { throw Stop.refused }
    }

    /// The first free name, one look for each. A name in another open record counts as taken.
    private func freeName(_ candidate: (Int) -> String) async throws -> String {
        for number in 1...999 {
            let name = candidate(number)
            if !taken(name), try await look(name) == nil { return name }
        }
        throw Stop.refused
    }

    // MARK: The source of a move that copies first

    enum SourceEnd: Equatable, Sendable {
        case gone
        /// It has changed, or the server can't show that it hasn't: nothing was deleted.
        case kept
        /// The answer is missing: it may still be there.
        case notSure
    }

    /// Deletes the original of a move after its copy is complete and has its name: only the version from before the copy, only a
    /// file, and once. A WebDAV server has to name a strong version for that.
    static func removeSource(_ name: String, like before: ServerLook, at place: any ServerPlace) async throws -> SourceEnd {
        guard before.isTold, place.kind != .webdav || before.version != nil else { return .kept }
        switch try await place.delete(name, like: before) {
        case .deleted, .gone: return .gone
        case .changed, .refused: return .kept
        case .noAnswer: return .notSure
        }
    }
}

// MARK: - Names

enum ServerNames {
    enum Word: String { case replaced, incomplete }
    /// Some servers take less than the usual 255 bytes.
    static let longest = 140

    /// The old file's hidden name, for this one Replace alone.
    static func hiddenOld() -> String { ".NX-bak-" + UUID().uuidString }

    /// `Letter 2.pdf`, as Keep both names it. The first one is the name itself. It never gets longer than the name was, unless it
    /// is short anyway. `short`: the server may have refused the name because of its length.
    static func numbered(_ name: String, isFolder: Bool, _ number: Int, short: Bool = false) -> String {
        let number = number > 1 ? " \(number)" : ""
        var (own, ending) = parts(name, isFolder: isFolder)
        // The same as in `Files.uniqueName`: what is long or odd is no ending.
        let isEnding = ending.count <= 13 && ending.dropFirst().allSatisfy { $0.isLetter || $0.isNumber }
        if !isEnding { (own, ending) = (name, "") }
        if !short, number.isEmpty || name.utf8.count + number.utf8.count <= longest { return own + number + ending }
        return fitted(name, isFolder: isFolder || !isEnding, stamp: number, otherwise: "New file",
                      bytes: short ? longest : max(longest, name.utf8.count), units: max(longest, name.utf16.count))
    }

    /// `Photos (replaced 2026-12-29 23.41)`, `Letter (replaced 2026-12-29 23.41) 2.pdf`.
    static func visible(_ name: String, isFolder: Bool, _ word: Word, at date: Date, number: Int = 1) -> String {
        // A dot at the start would hide it.
        fitted(String(name.drop { $0 == "." || $0 == " " }), isFolder: isFolder,
               stamp: " (\(word.rawValue) \(time(date)))" + (number > 1 ? " \(number)" : ""),
               otherwise: (word == .replaced ? "Old " : "New ") + (isFolder ? "folder" : "file"))
    }

    /// `Recovered-1A2B3C4D-Letter.pdf`, for what a record of an older version has left hidden.
    static func recovered(_ name: String, isFolder: Bool, id: UUID, number: Int = 1) -> String {
        fitted(name, isFolder: isFolder, prefix: "Recovered-\(id.uuidString.prefix(8))-", stamp: number > 1 ? " \(number)" : "",
               otherwise: isFolder ? "folder" : "file")
    }

    /// Only the thing's own name is shortened, at whole characters. When its ending alone is too long, nothing of the name stays.
    private static func fitted(_ name: String, isFolder: Bool, prefix: String = "", stamp: String, otherwise: String,
                               bytes: Int = longest, units: Int = longest) -> String {
        let (own, ending) = parts(name, isFolder: isFolder)
        let fixed = prefix + stamp + ending
        var bytes = bytes - fixed.utf8.count, units = units - fixed.utf16.count
        var short = ""
        for character in own {
            bytes -= character.utf8.count
            units -= character.utf16.count
            guard bytes >= 0, units >= 0 else { break }
            short.append(character)
        }
        while short.last == " " { short.removeLast() }
        let whole = prefix + short + stamp + ending
        return short.isEmpty || isKeptByWindows(whole) ? prefix + otherwise + stamp : whole
    }

    /// `con.tar (replaced …).gz` would still be the printer or the console for an older Windows.
    private static func isKeptByWindows(_ name: String) -> Bool {
        let first = name.prefix { $0 != "." }.trimmingCharacters(in: .whitespaces).uppercased()
        if ["CON", "PRN", "AUX", "NUL"].contains(first) { return true }
        return first.count == 4 && (first.hasPrefix("COM") || first.hasPrefix("LPT")) && "0123456789¹²³".contains(first.last ?? " ")
    }

    /// The own name, and the ending with its dot. An ending has no space.
    private static func parts(_ name: String, isFolder: Bool) -> (own: String, ending: String) {
        guard !isFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex,
              !name[dot...].contains(where: \.isWhitespace) else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }

    /// The iPhone's time in a fixed form, whatever its language and its calendar are.
    private static func time(_ date: Date) -> String {
        let t = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d-%02d-%02d %02d.%02d", locale: Locale(identifier: "en_US_POSIX"),
                      t.year ?? 0, t.month ?? 0, t.day ?? 0, t.hour ?? 0, t.minute ?? 0)
    }
}

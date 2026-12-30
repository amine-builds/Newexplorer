import XCTest
@testable import Newexplorer

// Build 84: the end of a Replace on a server, played through in every order around the app's real code (`App/ServerReplace.swift`).
//
// A made-up server in memory, up to two devices, and what can go wrong:
//  - an answer: refused, or none that is clear (lost, a 202, a 207). Then the server never did it, has done it, does it later, or, on
//    WebDAV with a folder, has moved only a part of what is in it;
//  - the app ends in the middle and starts again with the record that it has saved;
//  - somebody else saves, puts, renames, swaps or takes away something at the same moment, also with the same size and date, and also
//    with a hidden name, or has it open, so that the server refuses to rename it (SMB).
// Every look is at one single name, so somebody can act between two looks. A "byte" is a word with a name of its own, so a loss says
// what is lost. The world itself notes when an upload is complete and what stood there at the question, whatever the app has saved. From
// the moment it is complete an upload counts as the only one: somebody may have changed its source.
//
// Six known issues are left on purpose. A play that meets one names it with its number. Everything else that is lost, hidden, wrongly
// replaced or not told is red, with its shortest play.

// MARK: - The made-up world

private enum Server: CaseIterable { case smb, sftp, webdav
    /// No version, or it doesn't check it.
    case webdavByName
    var kind: ServerKind { self == .smb ? .smb : self == .sftp ? .sftp : .webdav }
    var deletesByName: Bool { self == .sftp || self == .webdavByName }
}
private enum Operation: CaseIterable { case copy, move }

/// Rules with a mistake built in. Each one has to be caught.
private enum Mistake: String, CaseIterable {
    case folderIsDeletedToo = "a folder is deleted too"
    case visibleName = "the old file is deleted under a visible name"
    case noLastLook = "no last look"
    case cleanUpDeletesTheOldOne = "the clean-up deletes the old one"
    case unfinishedFolderIsDeleted = "an unfinished folder is deleted"
    case unfinishedFileAfterRestart = "an unfinished file is deleted after a restart"
    case renameOverwrites = "a rename overwrites"
    case renameSentAgain = "a rename is sent again"
    case noLookAfterRoom = "no look after the old one has made room"
    case maybeCompleteIsDeleted = "an upload that may be complete is deleted"
    case unclearIsYes = "an unclear yes counts as a yes"
    case byName = "deletes by name where the server can do better"
    case forgotten = "the hidden names are forgotten after ten minutes"
    case skipsTheSecond = "a no to the first question skips the second"
    case triedOnce = "what turns up late is tried only once"
    case newVersion = "a new version is taken for the old one"
    case onlyTheLastName = "only the last visible name is remembered"
    case sourceNoLook = "no last look at the source"
    case sourceNewVersion = "the source's new version is taken"
    case sourceNoVersion = "the source is deleted without a strong version"
    var isAboutTheSource: Bool { [.sourceNoLook, .sourceNewVersion, .sourceNoVersion].contains(self) }
}

private struct Ended: Error {}

/// Up to 32 words, each with a name for the report.
private typealias Words = UInt32

private final class Thing {
    var kind: ServerLook.Kind
    var size: Int64
    var date: Double
    var words: Words
    /// On some disks (FAT, exFAT) this isn't for ever: `hasNewNumbers`.
    var number: UInt64
    var version: Int
    /// What the question was about.
    var asked: Words = 0
    /// Somebody has it open, so nobody can rename it. / The app has it open, so nobody can write into it.
    var isLocked = false, isOpen = false
    var wasLookedAt = false, isMistaken = false
    /// Somebody has given it a hidden name by hand.
    var isTheirName = false

    init(_ kind: ServerLook.Kind, _ size: Int64, _ date: Double, _ words: Words, number: Int) {
        (self.kind, self.size, self.date, self.words, self.number, version) = (kind, size, date, words, UInt64(number), number)
    }

    func look(_ server: Server) -> ServerLook {
        kind == .folder ? ServerLook(kind: .folder, number: server == .smb ? number : nil, version: server == .webdav ? "\(version)" : nil)
            : ServerLook(kind: kind, size: size, date: date, number: server == .smb ? number : nil, version: server == .webdav ? "\(version)" : nil)
    }
}

/// Plays one path of choices. `next` moves on to the next one until all are done. With dice: one random path after the other. Nine
/// times out of ten nothing goes wrong there, so that things also go wrong late in a play.
private final class Choices {
    private(set) var path: [(pick: Int, of: Int)]
    private var at = 0
    private let fixed: Int
    private var dice: UInt64?

    init(start: [(pick: Int, of: Int)] = [], dice: UInt64? = nil) { (path, fixed, self.dice) = (start, start.count, dice) }

    private func random(_ n: Int) -> Int {
        dice! &+= 0x9E37_79B9_7F4A_7C15
        var z = dice!
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(n))
    }

    func pick(_ n: Int, rare: Bool = false) -> Int {
        guard n > 1 else { return 0 }
        if at == path.count { path.append((dice == nil || rare && random(10) > 0 ? 0 : random(n), n)) }
        precondition(path[at].of == n)
        at += 1
        return path[at - 1].pick
    }

    func next() -> Bool {
        at = 0
        guard dice == nil else { path = []; return true }
        while path.count > fixed, path[path.count - 1].pick + 1 == path[path.count - 1].of { path.removeLast() }
        guard path.count > fixed else { return false }
        path[path.count - 1].pick += 1
        return true
    }
}

private struct Limits { var fail = 0, other = 0, crash = 0 }

/// What is played: everything but the choices.
private struct Game {
    var server: Server
    var isFolder = false
    var op = Operation.copy
    var limits = Limits()
    var devices = 1, tries = 1
    /// The old one and the new ones have the same size and date.
    var twins = false
    var mistake: Mistake?
    var isSource = false
    var newNumbers = false
    var name: String { "\(server) \(isFolder ? "folder" : "file") \(isSource ? "source" : "\(op)")" }
}

private enum Request {
    case look(String), open(String), put(String, Words, of: Words), rename(String, String, turn: Int?)
    case deleteOpen(Thing), deleteFile(String), deleteIf(String, String?), deleteEverything(String)
}
private enum Reply { case nothing, thing(Thing), done, refused, noAnswer(inPart: Bool) }
/// How one request goes.
private enum Way { case ok, noAnswer, refused, lost, lostButDone, lostDoneLater, inPart, endsBefore, endsAfter }

private enum Issue {
    static let moment = "known issue 1: a deletion by name, and somebody saves into the old file between the last look and the deletion"
    static let byName = "known issue 2: a deletion by name, and somebody has given something else the hidden name in that moment"
    static let atSource = "known issue 2: a deletion by name of what was moved, and something else has taken its name in that moment"
    static let silent = "known issue 3: a change that keeps size and date"
    static let twin = "known issue 3: another file with the same size and date is taken for the one from the question"
    static let version = "known issue 4: WebDAV, only the version is different after the rename. The app goes on, the old one stays visible"
    static let folder = "known issue 4: another folder is taken for the one from the question. It is kept and visible"
    static let late = "known issue 5: a folder is renamed only after the ten minutes. Nothing has the name, both are visible"
    static let split = "known issue 6: WebDAV, the server has moved only a part of a folder (207). Both parts are visible"
}

/// The server, the others, and how an answer can go wrong.
private final class World: @unchecked Sendable {
    let game: Game, server: Server, choices: Choices, isLogged: Bool
    var limits: Limits
    var fs: [(name: String, thing: Thing)] = []
    var late: [Request] = []
    var found: Set<String> = []
    private(set) var log: [String] = [], events = 0
    var now = World.start

    let wanted: String, old: Words
    var must: Words, mayGo: Words = 0, told: Words = 0, arrived: Words = 0
    var why: [Words: String] = [:]
    /// For each try: what the question was about, and what the look after step 3 has seen.
    var approved: [Int: (thing: Thing, words: Words, look: ServerLook)] = [:], seen: [Int: (thing: Thing, words: Words, look: ServerLook)] = [:]
    var uploads: [String: Thing] = [:]
    var split: [(Thing, Thing)] = []
    var theirs = 0, isTooLate = false
    let hasNewVersions: Bool
    /// SMB, a disk with FAT or exFAT: a new number with each rename, and when the server has forgotten the files for a while.
    let hasNewNumbers: Bool
    /// For a play with a fixed course: how this request goes. It can change the world itself.
    var script: ((Request) -> Way?)?
    private var count = 0

    init(_ game: Game, _ choices: Choices, isLogged: Bool = false) {
        (self.game, server, self.choices, self.isLogged, limits) = (game, game.server, choices, isLogged, game.limits)
        wanted = game.isFolder ? "Photos" : "Letter.pdf"
        old = game.isFolder ? 3 : 1
        must = old
        hasNewVersions = !game.isSource && server == .webdav && choices.pick(2) == 1
        hasNewNumbers = server == .smb && (game.newNumbers || choices.pick(2) == 1)
        fs = [(wanted, make(game.isFolder ? .folder : .file, game.twins ? 2 : 1, game.twins ? 50 : 1, old))]
    }

    // The words of a try: "new 10a" and "new 10b".
    static func new(_ turn: Int, _ piece: Int) -> Words { 1 << Words(2 + (turn / 10 - 1) * 4 + (turn % 10) * 2 + piece) }
    static func new(_ turn: Int) -> Words { new(turn, 0) | new(turn, 1) }
    func theirWord() -> Words { theirs += 1; let w: Words = 1 << Words(9 + theirs); must |= w; return w }
    static func describe(_ words: Words) -> String {
        var names: [String] = []
        for i in 0..<32 where words & (1 << Words(i)) != 0 {
            let n = i - 2
            if i < 2 { names.append(i == 0 ? "old a" : "old b") }
            else if i < 10 { names.append("new \(n / 4 + 1)\(n % 4 / 2)" + (n % 2 == 0 ? "a" : "b")) }
            else { names.append("theirs \(i - 9)") }
        }
        return names.joined(separator: ", ")
    }

    func note(_ line: @autoclosure () -> String) {
        events += 1
        if isLogged { log.append(line()) }
    }

    func make(_ kind: ServerLook.Kind, _ size: Int64, _ date: Double, _ words: Words) -> Thing {
        count += 1
        return Thing(kind, size, date, words, number: count)
    }
    func newVersion() -> Int { count += 1; return count }
    func find(_ name: String) -> Thing? { fs.first { $0.name == name }?.thing }
    private func take(_ name: String) -> Thing? { fs.firstIndex { $0.name == name }.map { fs.remove(at: $0).thing } }
    @discardableResult func put(_ name: String, _ thing: Thing) -> Thing {
        if let i = fs.firstIndex(where: { $0.name == name }) { fs[i].thing = thing } else { fs.append((name, thing)) }
        return thing
    }
    private static let start = Date(timeIntervalSince1970: 1_798_585_260)
    static let step = ServerReplace.patience + 60
    /// The visible names that the app would give now, worked out once for all plays.
    private static let shownNames: [[String]] = (0..<200).map { i in
        let isFolder = i < 100, date = start.addingTimeInterval(Double(i % 100) * step)
        return [1, 2].map { ServerNames.visible(isFolder ? "Photos" : "Letter.pdf", isFolder: isFolder, .replaced, at: date, number: $0) }
    }
    func shown(_ number: Int) -> String {
        World.shownNames[(game.isFolder ? 0 : 100) + Int(now.timeIntervalSince(World.start) / World.step)][number - 1]
    }

    // MARK: The server

    @discardableResult func carryOut(_ request: Request) -> Bool {
        switch request {
        case .look, .open: return true
        case let .deleteOpen(thing):                                           // through the open file, wherever it stands by now
            thing.isOpen = false
            guard let name = fs.first(where: { $0.thing === thing })?.name else { return false }
            gone(name)
            return true
        case let .put(name, word, mine):
            // WebDAV finds the upload by its name. SFTP and SMB hold it open, so a late piece follows it to its new name.
            var there = find(name)
            let byName = server.kind == .webdav, held = uploads[name]
            if let held, !byName { there = fs.contains { $0.thing === held } ? held : nil }
            if there == nil {
                if held != nil, !byName || game.isFolder { return false }
                there = put(name, make(game.isFolder ? .folder : .file, 0, 50, 0))
            }
            let thing = there!
            if held == nil { uploads[name] = thing }
            if thing.words & word == 0 { thing.words |= word; thing.size += 1; thing.version = newVersion() }
            if thing.words & mine == mine { arrived |= mine; forgets() }       // complete, and nobody has to say so
            return true
        case let .rename(from, to, turn):
            guard let there = find(from), !there.isLocked, find(to) == nil || game.mistake == .renameOverwrites else { return false }
            put(to, renamed(take(from)!))
            if let turn, to == wanted { judge(turn) }
            return true
        case let .deleteFile(name):
            guard let there = find(name), !(there.kind == .folder && (server == .smb || server == .sftp)) else { return false }
            gone(name)
            return true
        case let .deleteIf(name, version):
            guard let there = find(name), "\(there.version)" == version else { return false }
            gone(name)
            return true
        case let .deleteEverything(name):
            guard find(name) != nil else { return false }
            gone(name)
            return true
        }
    }

    /// A 207: some things of a folder have moved, the others haven't.
    private func moveInPart(_ from: String, _ to: String) {
        guard let there = find(from), !there.isLocked, find(to) == nil else { return }
        var moved: Words = 0, isNext = true
        for i in 0..<32 where there.words & (1 << Words(i)) != 0 { if isNext { moved |= 1 << Words(i) }; isNext.toggle() }
        there.words &= ~moved
        let part = put(to, make(there.kind, 1, there.date, moved))
        part.asked = there.asked & moved
        split.append((there, part))
    }

    private func renamed(_ thing: Thing) -> Thing {
        if hasNewVersions { thing.version = newVersion() }
        if hasNewNumbers { thing.number = UInt64(newVersion()) }
        return thing
    }

    /// The server has forgotten the files during a long copy.
    func forgets() { if hasNewNumbers { for (_, thing) in fs { thing.number = UInt64(newVersion()) } } }

    /// The new one has the name. Is what made room for it the one from the question?
    private func judge(_ turn: Int) {
        guard let (old, words, look) = seen[turn], let (thing, before, asked) = approved[turn] else { found.insert("REPLACED WITHOUT A LOOK"); return }
        if old === thing, old.kind == .folder || words == before { return }
        if look.kind != asked.kind || look.size != asked.size || look.date != asked.date {
            found.insert("REPLACED WITHOUT A QUESTION")
        } else if look.version != asked.version {
            found.insert(Issue.version)
        } else {
            found.insert(old.kind == .folder ? Issue.folder : old === thing ? Issue.silent : Issue.twin)
        }
    }

    private func gone(_ name: String) {
        let there = take(name)!
        note("      gone: a \(there.kind) with \(World.describe(there.words))")
        // What stood there at the question may go: it is replaced. Everything else that counts is a loss.
        mayGo |= there.asked
        let lost = there.words & (must | arrived) & ~there.asked
        told |= lost
        let isNamed = server.deletesByName && there.isTheirName && game.mistake != .noLastLook
        for i in 0..<32 where lost & (1 << Words(i)) != 0 {
            let word: Words = 1 << Words(i)
            found.insert(isNamed ? Issue.byName : why[word] ?? (there.isMistaken ? Issue.twin : "LOST: \(World.describe(word))"))
        }
        if there.kind == .folder, lost != 0, !isNamed { found.insert("A FOLDER IS DELETED") }
    }

    // MARK: The others, and requests that come late

    private enum Act {
        case nothing, late(Int), locks(String), saves(String), hidesTheOther(String), otherKind(String), takesAway(String), renames(String, String)
        case twin(String), savesQuietly(String), putsFile(String), putsFolder(String)
    }

    func meanwhile() {
        while true {
            guard limits.other > 0 || !late.isEmpty else { return }
            var can = [Act.nothing] + late.indices.map { .late($0) }
            if limits.other > 0 {
                let shown = self.shown(1), others = [wanted, shown, self.shown(2), ServerNames.numbered(wanted, isFolder: game.isFolder, 2)]
                for (n, t) in fs {
                    let isHere = !n.contains("/"), isHidden = n.hasPrefix(".NX"), isOld = n.hasPrefix(".NX-bak")
                    if server == .smb, !t.isLocked, isHere { can.append(.locks(n)) }
                    if isHidden {
                        // Who has the old file open still saves into it, and a hidden folder can get something new.
                        if t.kind == .folder || isOld, !t.isOpen { can.append(.saves(n)) }
                        // Hidden names can be shown. Somebody moves the old one away and gives its hidden name to what has the name now.
                        if isOld, find(wanted) != nil { can.append(.hidesTheOther(n)) }
                    } else if isHere {
                        if !t.isOpen { can.append(.saves(n)) }
                        can += [.otherKind(n), .takesAway(n)] + others.filter { find($0) == nil }.map { .renames(n, $0) }
                        if n == wanted, (t.kind == .folder) == game.isFolder { can.append(.twin(n)) }
                    } else { can += [.saves(n), .takesAway(n)] }
                    if t.kind == .file, !game.isFolder, !t.isOpen, isHere, !isHidden || isOld { can.append(.savesQuietly(n)) }
                }
                for n in [wanted, shown, source(1)] where find(n) == nil { can += [.putsFile(n), .putsFolder(n)] }
            }
            let act = can[choices.pick(can.count, rare: true)]
            switch act {
            case .nothing: return
            case let .late(i):
                let request = late.remove(at: i), ok = carryOut(request)
                note("   late: \(text(request)): \(ok ? "done" : "no effect")")
                continue
            default: break
            }
            limits.other -= 1
            note("   somebody \(act)")
            let isQuiet = server != .webdav                                    // a version tells of it
            switch act {
            case .nothing, .late: break
            case let .locks(n): find(n)!.isLocked = true; theirs += 1
            case let .takesAway(n): theirs += 1; put("their place/\(theirs)", take(n)!)
            case let .renames(n, m): theirs += 1; put(m, renamed(take(n)!))
            case let .hidesTheOther(n):
                theirs += 1
                put("their place/\(theirs)", take(n)!)
                put(n, renamed(take(wanted)!)).isTheirName = true
            case let .saves(n), let .savesQuietly(n):
                let t = find(n)!, w = theirWord()
                t.words |= w
                t.version = newVersion()
                var keeps = false
                if case .savesQuietly = act { keeps = true }
                if t.wasLookedAt { why[w] = Issue.moment } else if keeps, isQuiet { why[w] = Issue.silent }
                if !keeps { t.size += 1; t.date = Double(100 + theirs) }
            case let .twin(n):
                let w = theirWord(), gone = take(n)!
                mayGo |= gone.words                                            // they have deleted it themselves
                put(n, make(gone.kind, gone.size, gone.date, w))
                if server != .webdav { why[w] = Issue.twin }                  // a version tells them apart
            case let .otherKind(n):
                let w = theirWord(), gone = take(n)!
                mayGo |= gone.words
                put(n, make(gone.kind == .folder ? .file : .folder, 1, Double(100 + theirs), w))
            case let .putsFile(n): let w = theirWord(); put(n, make(.file, 1, Double(100 + theirs), w))
            case let .putsFolder(n): let w = theirWord(); put(n, make(.folder, 1, Double(100 + theirs), w))
            }
        }
    }

    func source(_ device: Int) -> String { "another folder/\(device)/\(wanted)" }
    func text(_ request: Request) -> String {
        if case let .put(name, word, _) = request { return "put \(name) \(World.describe(word))" }
        if case let .deleteOpen(thing) = request { return "delete \(World.describe(thing.words)) through the open file" }
        return "\(request)"
    }

    // MARK: One request of the app

    func request(_ request: Request) throws -> Reply {
        meanwhile()
        var ways = [Way.ok], isLook = false
        switch request {
        case .look: isLook = true; if limits.fail > 0 { ways += [.noAnswer] }
        case .open: isLook = true; if limits.fail > 0 { ways += [.noAnswer, .refused] }
        default: if limits.fail > 0 { ways += [.refused, .lost, .lostButDone, .lostDoneLater] }
        }
        if limits.crash > 0 { ways += isLook ? [.endsBefore] : [.endsBefore, .endsAfter] }
        if limits.fail > 0, case let .rename(from, _, _) = request, server.kind == .webdav, find(from)?.kind == .folder { ways.append(.inPart) }
        let way = script?(request) ?? ways[choices.pick(ways.count, rare: true)]
        if way != .ok || !isLook { note(text(request) + (way == .ok ? "" : ": \(way)")) }
        var open: Thing?
        if case let .deleteOpen(thing) = request { open = thing }
        switch way {
        case .endsBefore, .endsAfter:
            limits.crash -= 1
            if way == .endsAfter { carryOut(request) } else { open?.isOpen = false }
            throw Ended()
        case .ok: break
        case .refused: limits.fail -= 1; return .refused
        case .noAnswer, .lost, .lostButDone, .lostDoneLater, .inPart:
            limits.fail -= 1
            if way == .lostButDone { carryOut(request) }
            if way == .inPart, case let .rename(from, to, _) = request { moveInPart(from, to) }
            if way == .lostDoneLater { late.append(request) } else { open?.isOpen = false }     // an open file stays open until then
            if game.mistake == .unclearIsYes, !isLook { return .done }
            return .noAnswer(inPart: way == .inPart)
        }
        switch request {
        case let .look(name): return find(name).map { .thing($0) } ?? .nothing
        case let .open(name):
            guard let there = find(name) else { return .nothing }
            guard there.kind == .file, !there.isLocked else { return .refused }
            there.isOpen = true
            return .thing(there)
        default:
            if carryOut(request) { return .done }
            note("      refused")
            return .refused
        }
    }
}

// MARK: - The app's side

/// Two devices take turns: only one runs at a time, up to its next request.
private final class Turns: @unchecked Sendable {
    private let lock = NSLock()
    private var parked: [Int: CheckedContinuation<Void, Never>] = [:], over: Set<Int> = []
    private var running: Int
    private var driver: CheckedContinuation<Void, Never>?
    init(_ devices: Int) { running = devices }

    private func stopped(_ change: () -> Void) {
        lock.lock()
        change()
        running -= 1
        let waiting = running == 0 ? driver : nil
        if waiting != nil { driver = nil }
        lock.unlock()
        waiting?.resume()
    }
    func park(_ i: Int) async { await withCheckedContinuation { c in stopped { parked[i] = c } } }
    func finish(_ i: Int) { stopped { over.insert(i) } }
    /// Waits until nobody runs, and says who can go on.
    func ready() async -> [Int] {
        await withCheckedContinuation { c in
            lock.lock()
            let isQuiet = running == 0
            if !isQuiet { driver = c }
            lock.unlock()
            if isQuiet { c.resume() }
        }
        return lock.withLock { parked.keys.sorted() }
    }
    func go(_ i: Int) {
        let next = lock.withLock { running = 1; return parked.removeValue(forKey: i) }
        next?.resume()
    }
}

/// The three functions of the app's protocol, for the made-up server, and the mistakes that are built in from the outside.
private final class Place: ServerPlace, @unchecked Sendable {
    let world: World, device: Int
    var turns: Turns?
    private let mistake: Mistake?
    /// The try whose steps 2 to 5 are running. Then the look after step 3 and the rename of step 4 are noted.
    var turn: Int?
    var asked: ServerLook?
    /// The words of what this try brings.
    var mine: Words = 0
    var isAfterRestart = false
    var hadTrouble = false
    /// The app has ended between two requests: nothing is saved any more, and the next request never goes out.
    var isEnded = false
    private enum Step { case none, madeRoom(String), looked }
    private var step = Step.none
    /// The version that a folder with the wanted name had at the last look.
    private var folderVersion: String?
    private var lastLook: [String: ServerLook.Kind] = [:], unclear: Set<String> = []
    private var translated: [String: String] = [:]
    private var skipsTheRest = false
    /// Is this name in the record that the app has saved?
    var isSaved: (String) -> Bool = { _ in true }

    var kind: ServerKind { world.server.kind }
    var ignoresCase: Bool { world.server == .smb }

    init(_ world: World, device: Int, turns: Turns?) { (self.world, self.device, self.turns, mistake) = (world, device, turns, world.game.mistake) }

    func begin(turn: Int? = nil, asked: ServerLook? = nil, mine: Words = 0) {
        (self.turn, self.asked, self.mine, hadTrouble, skipsTheRest, step) = (turn, asked, mine, false, false, .none)
        if turn != nil { unclear = [] }                                        // a new question is a new request
    }

    private func ask(_ request: Request) async throws -> Reply {
        await turns?.park(device)
        if isEnded { throw Ended() }
        let reply = try world.request(request)
        if case .refused = reply { hadTrouble = true }
        if case .noAnswer = reply { hadTrouble = true }
        return reply
    }

    private func text(_ name: ServerName) -> String {
        switch name {
        case let .here(name): return translated[name] ?? name
        case let .path(path): return path
        }
    }

    func look(at name: ServerName) async throws -> ServerSight {
        let name = text(name)
        if skipsTheRest, name.hasPrefix(".NX-up") { return .nothing }
        var isAfterRoom = false
        if case let .madeRoom(aside) = step, aside == name { isAfterRoom = true }
        step = .none
        switch try await ask(.look(name)) {
        case .noAnswer: return .noAnswer
        case let .thing(thing):
            var look = thing.look(world.server)
            lastLook[name] = look.kind
            if name == world.wanted { folderVersion = look.kind == .folder ? look.version : nil }
            unclear = unclear.filter { !$0.hasPrefix(name + " ") }
            if isAfterRoom, let turn, let asked {
                world.seen[turn] = (thing, thing.words, look)
                step = .looked
                if mistake == .noLookAfterRoom { look = asked }
                if mistake == .newVersion, look.isSame(as: asked, renamed: true) { look.version = asked.version }
            }
            return .thing(look)
        default: return .nothing
        }
    }

    func rename(_ from: ServerName, to name: String) async throws -> ServerAnswer {
        let old = text(from)
        if name != world.wanted, !isSaved(name) { world.found.insert("A NAME THAT ISN'T IN THE RECORD YET") }
        var name = name
        if mistake == .visibleName, name.hasPrefix(".NX-bak") {
            translated[name] = world.shown(1)
            name = world.shown(1)
        }
        if turn != nil, old == world.wanted, let asked, asked.kind == .folder, folderVersion != asked.version { world.found.insert("A CHANGED FOLDER MAKES ROOM") }
        var isStep4 = false
        if case .looked = step, name == world.wanted { isStep4 = true }
        step = .none
        // The mistakes that delete instead of giving a visible name.
        if mistake == .cleanUpDeletesTheOldOne, old.hasPrefix(".NX-bak"), name != world.wanted { return answer(try await ask(.deleteFile(old))) }
        if old.hasPrefix(".NX-up"), name.contains("(incomplete") {
            if mistake == .unfinishedFolderIsDeleted, world.game.isFolder { return answer(try await ask(.deleteEverything(old))) }
            if mistake == .unfinishedFileAfterRestart, isAfterRestart, let there = world.find(old), there.kind == .file {
                return answer(try await ask(.deleteFile(old)))
            }
        }
        let key = "\(old) -> \(name)"
        if unclear.contains(key) { world.found.insert("SENT AGAIN WITHOUT A LOOK") }
        var reply = try await ask(.rename(old, name, turn: isStep4 ? turn : nil))
        if case .noAnswer = reply {
            unclear.insert(key)
            if mistake == .renameSentAgain {
                world.note("      sent again")
                reply = try await ask(.rename(old, name, turn: isStep4 ? turn : nil))
            }
        }
        if case .done = reply {
            if turn != nil, old == world.wanted, name != world.wanted { step = .madeRoom(name) }
            if isStep4 { world.must |= mine }
        }
        if case .refused = reply, mistake == .skipsTheSecond, !old.hasPrefix(".NX-up"), old != world.wanted, !old.contains("/") { skipsTheRest = true }
        return answer(reply)
    }

    private func answer(_ reply: Reply) -> ServerAnswer {
        switch reply {
        case .done, .nothing, .thing: return .done
        case .refused: return .refused
        case let .noAnswer(inPart): return .noAnswer(inPart: inPart)
        }
    }

    func delete(_ name: String, like seen: ServerLook) async throws -> ServerDeletion {
        let name = text(.here(name)), isOld = !name.hasPrefix(".NX-up")
        step = .none
        if mistake != .visibleName, !ReplaceRecord.isHidden(name) { world.found.insert("A DELETION OF A VISIBLE NAME") }
        if lastLook[name] != .file, mistake != .noLookAfterRoom { world.found.insert("A DELETION WITHOUT A LOOK THAT HAS SHOWN A FILE") }
        if !unclear.insert("delete \(name)").inserted { world.found.insert("SENT AGAIN WITHOUT A LOOK") }
        if world.server == .smb, mistake != .byName {
            let file: Thing
            switch try await ask(.open(name)) {
            case .nothing: return .gone
            case let .thing(thing):
                file = thing
                // Size and date can't tell them apart.
                if isOld, let turn, let approved = world.approved[turn] { file.isMistaken = file !== approved.thing }
            case .noAnswer: return .noAnswer
            default: return .refused
            }
            guard file.look(.smb) == seen || mistake == .noLastLook else { file.isOpen = false; return .changed }
            switch try await ask(.deleteOpen(file)) {
            case .done: return .deleted
            case .noAnswer: return .noAnswer
            default: file.isOpen = false; return .refused
            }
        }
        let send = { () async throws -> ServerAnswer in
            if let there = self.world.find(name), self.world.server.deletesByName {
                there.wasLookedAt = true                                       // size and date can't tell them apart
                if isOld, let turn = self.turn, let approved = self.world.approved[turn] { there.isMistaken = there !== approved.thing }
            }
            if self.world.server == .webdav, self.mistake != .byName {
                let version = self.mistake == .newVersion ? self.world.find(name).map { "\($0.version)" } : seen.version
                return self.answer(try await self.ask(.deleteIf(name, version)))
            }
            return self.answer(try await self.ask(.deleteFile(name)))
        }
        guard mistake == .noLastLook else {
            var seen = seen
            if mistake == .newVersion, let there = world.find(name) { seen.version = there.look(world.server).version }
            return try await deleteAfterLook(name, like: seen, send: send)
        }
        switch try await send() {
        case .done: return .deleted
        case .refused: return .refused
        case .noAnswer: return .noAnswer
        }
    }
}

/// What a device keeps on its disk for one Replace.
private final class Kept: @unchecked Sendable {
    var record: ReplaceRecord
    let words: Words
    var looks = 0
    /// Every name that the app has told, in the order of the messages.
    var told: Set<String> = []
    init(_ record: ReplaceRecord, words: Words) { (self.record, self.words) = (record, words) }
    var isOpen: Bool { record.state == .open }
}

/// One device with its own records.
private final class Device: @unchecked Sendable {
    let world: World, number: Int, place: Place, turns: Turns?
    var records: [Kept] = []
    /// Open records of files in a folder, and the folder's name in them. Two are in the old one from the start.
    var files: [(folder: Thing, name: String)] = []
    private var mistake: Mistake? { world.game.mistake }

    init(_ world: World, _ number: Int, _ turns: Turns?) {
        (self.world, self.number, self.turns) = (world, number, turns)
        place = Place(world, device: number, turns: turns)
        place.isSaved = { [unowned self] name in records.contains { [$0.record.aside].contains(name) || $0.record.shown.contains(name) || $0.record.given.contains(name) } }
        if world.game.isFolder, world.game.devices == 1 { files = [(world.fs[0].thing, world.wanted), (world.fs[0].thing, world.wanted)] }
        if world.game.op == .move {                                            // what this device moves is there from the start
            let mine = World.new(number * 10)
            world.must |= mine
            world.put(world.source(number), world.make(world.game.isFolder ? .folder : .file, 2, 50, mine))
        }
    }

    func run() async {
        for turn in 0..<world.game.tries { await replace(number * 10 + turn) }
        while records.contains(where: { $0.isOpen && $0.looks < 9 }) { await open(final: false) }
    }

    /// Each time the folder is opened.
    func open(final: Bool) async {
        for kept in records where final || kept.looks < 9 { if kept.record.state != .done { await lookAgain(kept) } }
    }

    private func app(_ kept: Kept) -> ServerReplace {
        let world = world, others = records.filter { $0 !== kept }, ignoresCase = place.ignoresCase
        return ServerReplace(kept.record, at: place, clock: { world.now },
                             taken: { ReplaceRecord.isTaken($0, in: others.map(\.record), ignoresCase: ignoresCase) },
                             follow: { [unowned self] in follow($0, $1) }, save: { [unowned self] in if !place.isEnded { kept.record = $0 } })
    }

    /// The records go along with their folder. The app can end in the middle of it, and after it, before the record of the Replace is saved.
    private func follow(_ old: String, _ new: String) {
        guard !place.isEnded, let first = files.firstIndex(where: { $0.name == old }) else { return }
        let way = world.limits.crash > 0 ? world.choices.pick(3) : 0
        for i in files.indices where files[i].name == old && (way != 1 || i == first) { files[i].name = new }
        world.note("   records: \(old) > \(new)" + ["", ", in the middle the app ends", ", then the app ends"][way])
        if way > 0 { world.limits.crash -= 1; place.isEnded = true }
    }

    /// The app has ended. What it has saved is all that it knows.
    private func restart(_ kept: Kept) {
        place.isAfterRestart = true
        place.isEnded = false
        for kept in records {
            // Through the file, as in the app.
            do { kept.record = try JSONDecoder().decode(ReplaceRecord.self, from: JSONEncoder().encode(kept.record)) }
            catch { world.found.insert("A RECORD CAN'T BE READ: \(error)") }
        }
    }

    private func replace(_ turn: Int) async {
        await turns?.park(number)
        await open(final: false)
        guard let was = world.find(world.wanted) else { return }               // nothing there to replace any more
        let asked = was.look(world.server), isCopy = world.game.op == .copy
        let first = isCopy ? turn : number * 10, mine = World.new(first)       // a second try moves the same source
        guard isCopy || world.find(world.source(number)) != nil else { return }
        world.approved[turn] = (was, was.words, asked)
        if asked.kind == .file { was.asked = was.words }
        let hidden = ".NX-up-\(turn)"
        let kept = Kept(isCopy ? .arriving(world.wanted, replacing: asked, hidden: hidden)
                            : .moving(world.wanted, replacing: asked, from: world.source(number)), words: mine)
        records.append(kept)
        place.begin(turn: turn, asked: asked, mine: mine)
        var app = app(kept)
        do {
            var end: ReplaceEnd?
            if isCopy {
                for piece in 0..<2 where end == nil {
                    let isAll = piece == 1 && mistake != .maybeCompleteIsDeleted
                    switch try world.request(.put(hidden, World.new(turn, piece), of: mine)) {
                    case .refused: end = try await app.notArrived(sent: Int64(piece + 1), all: isAll, refused: true)
                    case .noAnswer: end = try await app.notArrived(sent: Int64(piece + 1), all: isAll, refused: false)
                    default: break
                    }
                }
            }
            // Something in the new one has no name yet, so the copy has failed.
            if end != nil, world.game.isFolder, world.game.devices == 1, let new = world.uploads[hidden] { files.append((new, hidden)) }
            if end == nil { end = try await app.run() }
            if place.isEnded { throw Ended() }
            if let end { kept.told.formUnion([end.old, end.new].compactMap { $0 } + end.parts) }
            if mistake == .folderIsDeletedToo, end?.how == .done, world.game.isFolder, let aside = kept.record.aside {
                _ = try world.request(.deleteEverything(aside))
            }
            after(kept)
        } catch {
            restart(kept)
            await lookAgain(kept)
        }
        place.begin()
    }

    private func lookAgain(_ kept: Kept) async {
        kept.looks += 1
        var isWatching = false
        if case .watching = kept.record.state { isWatching = true }
        if kept.looks > 3 || isWatching || world.choices.pick(2) == 1 {        // ten minutes have passed
            if !world.late.isEmpty { world.isTooLate = true }
            world.now += World.step
        }
        place.begin()
        var app = app(kept)
        do {
            try await app.lookAgain()
            if place.isEnded { throw Ended() }
        } catch { restart(kept); return }
        if let notice = kept.record.notice { kept.told.formUnion([notice.old].compactMap { $0 } + notice.new + notice.parts) }
        after(kept)
    }

    private func after(_ kept: Kept) {
        if let hidden = kept.record.hidden, let name = kept.record.visibleNew { follow(hidden, name) }
        switch (mistake, kept.record.state) {
        case (.forgotten, .watching): kept.record.state = .done
        case (.triedOnce, .open) where place.hadTrouble: kept.record.state = .watching(since: world.now)
        case (.onlyTheLastName, _): kept.record.shown = kept.record.shown.suffix(1)
        default: break
        }
    }
}

// MARK: - One play

private func play(_ world: World) async {
    let turns = world.game.devices > 1 ? Turns(world.game.devices) : nil
    let devices = (1...world.game.devices).map { Device(world, $0, turns) }
    if let turns {
        for device in devices { Task { await device.run(); turns.finish(device.number) } }
        while true {
            let ready = await turns.ready()
            guard !ready.isEmpty else { break }
            turns.go(ready[world.choices.pick(ready.count)])
        }
    } else {
        await devices[0].run()
    }
    world.meanwhile()
    world.limits = Limits()
    while !world.late.isEmpty {
        let request = world.late.removeFirst()
        world.note("   after the ten minutes: \(world.text(request))")
        world.carryOut(request)
        world.isTooLate = true
    }
    // The old one may be stuck for as long as another program has it open. The new one is visible all the same.
    for kept in devices.flatMap(\.records) where !world.isTooLate {
        if let hidden = kept.record.hidden, let there = world.find(hidden), !there.isLocked, !there.isTheirName { world.found.insert("THE NEW ONE IS STILL HIDDEN") }
    }
    for (_, thing) in world.fs { thing.isLocked = false }                      // one day the other program is closed, and the folder is opened again
    for device in devices {
        device.place.turns = nil
        await device.open(final: true)
    }
    // ------------------------------------------------------------ is anything missing?
    let isSeen = world.fs.reduce(Words(0)) { $1.name.hasPrefix(".NX") && !$1.thing.isTheirName ? $0 : $0 | $1.thing.words }
    let lost = (world.must | world.arrived) & ~(isSeen | world.mayGo | world.told)
    if lost != 0 { world.found.insert("LOST: \(World.describe(lost))") }
    if world.fs.contains(where: { $0.name.hasPrefix(".NX") && !$0.thing.isTheirName }) { world.found.insert("STILL HIDDEN") }
    if world.split.contains(where: { a, b in a.words != 0 && b.words != 0 && [a, b].allSatisfy { x in world.fs.contains { $0.thing === x } } }) { world.found.insert(Issue.split) }
    if world.find(world.wanted) == nil, world.theirs == 0 { world.found.insert(world.isTooLate && world.game.isFolder ? Issue.late : "NOTHING HAS THE NAME") }
    // Does the app say where things are? Whoever renames something himself knows it, and what a server does after the ten minutes nobody can.
    if world.theirs == 0, !(world.isTooLate && world.game.isFolder) {
        let told = devices.flatMap(\.records).reduce(into: Set<String>()) { $0.formUnion($1.told) }
        for (name, _) in world.fs where name != world.wanted && !name.contains("/") && !told.contains(name) { world.found.insert("NOT TOLD") }
        // Whoever opens a folder looks for the hidden files that stand in its records.
        for (folder, name) in devices.flatMap(\.files) where world.split.isEmpty {
            if let now = world.fs.first(where: { $0.thing === folder })?.name, now != name { world.found.insert("THE RECORDS OF ITS FILES ARE ELSEWHERE") }
        }
    }
}

/// The source of a move that copies first: a file on SMB, SFTP or another WebDAV server.
private final class SourcePlace: ServerPlace, @unchecked Sendable {
    let world: World, shown: Server
    var before: ServerLook!
    var copied: Words = 0
    private var isDeleting = false
    private var mistake: Mistake? { world.game.mistake }
    var kind: ServerKind { shown.kind }
    var ignoresCase: Bool { false }
    init(_ world: World, shown: Server) { (self.world, self.shown) = (world, shown) }

    func others(_ moment: String) {
        while world.limits.other > 0, let there = world.find(world.wanted) {
            let can = ["nothing", "another file", "a folder", "a file with the same size and date"]
                + (there.isOpen ? [] : ["saves", "saves and keeps size and date", "saves without any trace"])
            let act = can[world.choices.pick(can.count)]
            if act == "nothing" { return }
            world.limits.other -= 1
            let w = world.theirWord(), isTwin = act.hasPrefix("a file with")
            world.note("   somebody: \(act) (\(moment))")
            if !act.hasPrefix("saves") {
                let i = world.fs.firstIndex { $0.name == world.wanted }!
                world.fs[i].name = "their place/\(world.theirs)"
                world.put(world.wanted, world.make(act == "a folder" ? .folder : .file, isTwin ? there.size : 1, isTwin ? there.date : Double(100 + world.theirs), w))
                if isTwin, shown == .sftp || shown == .smb { world.why[w] = Issue.twin }
            } else {
                there.words |= w
                if act != "saves without any trace" { there.version = world.newVersion() }
                if act == "saves" { there.size += 1; there.date = Double(100 + world.theirs) }
            }
            if act == "saves without any trace" || act == "saves and keeps size and date" && shown != .webdav { world.why[w] = Issue.silent }
            else if isDeleting, world.server.deletesByName, world.why[w] == nil { world.why[w] = act.hasPrefix("saves") ? Issue.moment : Issue.atSource }
        }
    }

    func look(at name: ServerName) async throws -> ServerSight {
        if mistake == .sourceNoLook { return .thing(before) }
        return world.find(world.wanted).map { .thing($0.look(shown)) } ?? .nothing
    }
    func rename(_ from: ServerName, to name: String) async throws -> ServerAnswer { .refused }

    func delete(_ name: String, like seen: ServerLook) async throws -> ServerDeletion {
        if world.server == .smb {
            guard let file = world.find(name) else { return .gone }
            guard file.kind == .file, file.look(.smb).isSame(as: seen) || mistake == .sourceNoLook else { return .changed }
            file.isOpen = true
            return try send(file, nil)
        }
        return try await deleteAfterLook(name, like: seen) {
            switch try self.send(nil, seen.version) { case .deleted: return .done; case .noAnswer: return .noAnswer(inPart: false); default: return .refused }
        }
    }

    /// One deletion in every case.
    private func send(_ open: Thing?, _ version: String?) throws -> ServerDeletion {
        isDeleting = true
        others("between the last look and the deletion")
        let way = world.choices.pick(world.limits.fail > 0 ? 3 : 2)
        if way == 1 { return .noAnswer }
        if way == 2 { world.note("   no clear answer, the deletion is carried out later"); others("before the late deletion") }
        guard let there = open ?? world.find(world.wanted) else { return .gone }
        if there.kind == .folder, world.server == .smb || world.server == .sftp { return .refused }
        if world.server == .webdav, "\(there.version)" != version { return .changed }
        world.note("delete a \(there.kind) with \(World.describe(there.words))")
        let lost = there.words & ~copied
        for i in 0..<32 where lost & (1 << Words(i)) != 0 {
            let word: Words = 1 << Words(i)
            world.found.insert(world.why[word] ?? "LOST: \(World.describe(word))")
        }
        if there.kind == .folder, !world.found.contains(Issue.atSource) { world.found.insert("A FOLDER IS DELETED") }
        return way == 2 ? .noAnswer : .deleted
    }

    static func play(_ world: World) async {
        // Some name a version and don't check it.
        let shown: Server = world.server == .webdavByName && world.game.mistake != .sourceNoVersion && world.choices.pick(2) == 1 ? .webdav : world.server
        let place = SourcePlace(world, shown: shown)
        let before = world.find(world.wanted)!.look(shown)
        place.before = before
        place.others("before the copy")
        guard world.find(world.wanted)?.look(shown) == before else { return }  // it isn't the file from the list: nothing is copied
        place.others("before the reading")
        place.copied = world.find(world.wanted)!.words
        world.forgets()
        place.others("before the last look")
        var like = before
        if world.game.mistake == .sourceNewVersion { like.version = world.find(world.wanted)?.look(shown).version }
        if world.game.mistake == .sourceNoVersion, like.version == nil, world.server == .webdavByName {
            _ = try? await place.delete(world.wanted, like: like)
            return
        }
        let end = try? await ServerReplace.removeSource(world.wanted, like: like, at: place)
        if shown == .webdavByName, end != .kept { world.found.insert("DELETED WITHOUT A VERSION") }
    }
}

private func playOnce(_ game: Game, _ choices: Choices, isLogged: Bool = false) async -> World {
    let world = World(game, choices, isLogged: isLogged)
    if game.isSource { await SourcePlace.play(world) } else { await play(world) }
    return world
}

// MARK: - All plays

private struct Result {
    var plays = 0
    var isWhole = true
    /// Each thing that was found: how often, and the choices of its shortest play.
    var found: [String: (count: Int, events: Int, game: Game, path: [(pick: Int, of: Int)])] = [:]

    mutating func add(_ other: Result) {
        plays += other.plays
        isWhole = isWhole && other.isWhole
        for (what, new) in other.found {
            if let old = found[what] { found[what] = old.events <= new.events ? (old.count + new.count, old.events, old.game, old.path) : (old.count + new.count, new.events, new.game, new.path) }
            else { found[what] = new }
        }
    }
    mutating func note(_ world: World, _ choices: Choices) {
        plays += 1
        for what in world.found {
            if let old = found[what], old.events <= world.events { found[what]!.count += 1 }
            else { found[what] = ((found[what]?.count ?? 0) + 1, world.events, world.game, choices.path) }
        }
    }
    var wrong: [String] { found.keys.filter { !$0.hasPrefix("known issue") }.sorted() }
    var issues: String {
        let counts = Dictionary(found.filter { $0.key.hasPrefix("known issue") }.map { (String($0.key.prefix(13)), $0.value.count) }, uniquingKeysWith: +)
        return counts.isEmpty ? "no known issue met" : counts.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value) plays)" }.joined(separator: ", ")
    }
    /// The shortest play of a finding, played once more with its log.
    func shortest(_ what: String) async -> String {
        guard let (count, _, game, path) = found[what] else { return "" }
        let world = await playOnce(game, Choices(start: path), isLogged: true)
        return "\(what)  (\(count) plays), the shortest one, \(game.name):\n" + world.log.map { "    " + $0 }.joined(separator: "\n")
    }
}

private enum Plays {
    /// The first choices, so that all processors share one game. Together the parts are every play exactly once.
    static func parts(_ game: Game, _ wanted: Int) async -> [[(pick: Int, of: Int)]] {
        var open: [[(pick: Int, of: Int)]] = [[]], whole: [[(pick: Int, of: Int)]] = [], at = 0
        while at < open.count, open.count - at < wanted {
            let start = open[at], choices = Choices(start: start)
            at += 1
            _ = await playOnce(game, choices)
            if choices.path.count == start.count { whole.append(start); continue }
            let n = choices.path[start.count].of
            open += (0..<n).map { start + [($0, n)] }
        }
        return whole + open[at...]
    }

    static func run(_ game: Game, _ choices: Choices, until end: Date = .distantFuture, stopAtFirst: Bool = false) async -> Result {
        var result = Result()
        repeat {
            let world = await playOnce(game, choices)
            result.note(world, choices)
            if stopAtFirst, !result.wrong.isEmpty { break }
            if result.plays & 63 == 0, Date() > end { result.isWhole = false; break }
        } while choices.next()
        return result
    }

    /// Every order. If that would take longer than a minute here (or SERVER_REPLACE_SECONDS), random plays for 20 seconds.
    static func all(_ title: String, _ games: [Game], seconds: TimeInterval = 60) async -> Result {
        let begin = Date(), seconds = ProcessInfo.processInfo.environment["SERVER_REPLACE_SECONDS"].flatMap(Double.init) ?? seconds
        var jobs: [(Game, [(pick: Int, of: Int)])] = []
        for game in games { jobs += await parts(game, 40).map { (game, $0) } }
        jobs.shuffle()
        let limit = begin.addingTimeInterval(seconds)
        // The jobs are mixed, so a sixth of the time shows whether the rest fits.
        let first = Array(jobs.prefix(jobs.count / 6)), rest = Array(jobs.dropFirst(jobs.count / 6))
        var result = await together(first, until: begin.addingTimeInterval(seconds / 6))
        let isInTime = result.isWhole
        if isInTime { result.add(await together(rest, until: limit)) }
        if isInTime, result.isWhole {
            print("\(title): every order, \(result.plays) plays in \(Int(Date().timeIntervalSince(begin))) s, \(result.issues)")
        } else {
            result.add(await random(title, games, seconds: 20))
        }
        return result
    }

    private static func together(_ jobs: [(Game, [(pick: Int, of: Int)])], until end: Date) async -> Result {
        await withTaskGroup(of: Result.self) { group in
            var result = Result(), next = 0
            func add() {
                guard next < jobs.count else { return }
                let (game, start) = jobs[next]
                next += 1
                group.addTask { await run(game, Choices(start: start), until: end) }
            }
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount { add() }
            while let one = await group.next() { result.add(one); add() }
            return result
        }
    }

    /// The number that the dice start from is printed. With SERVER_REPLACE_SEED the same plays come again.
    static func random(_ title: String, _ games: [Game], seconds: TimeInterval) async -> Result {
        let seed = ProcessInfo.processInfo.environment["SERVER_REPLACE_SEED"].flatMap(UInt64.init) ?? UInt64.random(in: 1...UInt64(UInt32.max))
        let end = Date().addingTimeInterval(seconds), processors = ProcessInfo.processInfo.activeProcessorCount
        let result = await withTaskGroup(of: Result.self) { group in
            for p in 0..<processors {
                group.addTask {
                    // One game after the other, a hundred plays each.
                    var result = Result(), round = 0
                    let dice = games.indices.map { Choices(dice: seed &+ UInt64(p * 1000 + $0) &* 0x1234_5678_9ABC_DEF1) }
                    while Date() < end {
                        let i = (round + p) % games.count
                        for _ in 0..<100 { let world = await playOnce(games[i], dice[i]); result.note(world, dice[i]); _ = dice[i].next() }
                        round += 1
                    }
                    return result
                }
            }
            return await group.reduce(into: Result()) { $0.add($1) }
        }
        print("\(title): at random, \(result.plays) plays in \(Int(seconds)) s, started from \(seed), \(result.issues)")
        return result
    }
}

// MARK: - The tests

final class ServerReplaceTests: XCTestCase {
    private func servers(_ limits: Limits, folders: [Bool] = [true, false], change: (inout Game) -> Void = { _ in }) -> [Game] {
        Server.allCases.flatMap { server in
            folders.flatMap { isFolder in
                Operation.allCases.map { op in
                    var game = Game(server: server, isFolder: isFolder, op: op, limits: limits)
                    change(&game)
                    return game
                }
            }
        }
    }

    private func check(_ result: Result, file: StaticString = #filePath, line: UInt = #line) async {
        for what in result.wrong { XCTFail(await result.shortest(what), file: file, line: line) }
    }

    // Three runs with two kinds of trouble in one play.
    func testABadAnswerAndAChangeBySomebodyElse() async { await check(await Plays.all("A bad answer and a change", servers(Limits(fail: 1, other: 1)))) }
    func testABadAnswerAndAnEndOfTheApp() async { await check(await Plays.all("A bad answer and an end of the app", servers(Limits(fail: 1, crash: 1)))) }
    func testAChangeAndAnEndOfTheApp() async { await check(await Plays.all("A change and an end of the app", servers(Limits(other: 1, crash: 1)))) }

    /// All three kinds together are too many for every order.
    func testAllKindsOfTroubleAtRandom() async {
        await check(await Plays.random("All three kinds", servers(Limits(fail: 1, other: 1, crash: 1)), seconds: 20))
    }

    func testTheSameSizeAndDate() async {
        await check(await Plays.all("The same size and date", servers(Limits(other: 1)) { $0.twins = true } + servers(Limits(fail: 1)) { $0.twins = true }))
    }

    func testASecondTryRightAfterTheFirst() async {
        await check(await Plays.all("A second try", servers(Limits(fail: 1)) { $0.tries = 2 } + servers(Limits(crash: 1)) { $0.tries = 2 }, seconds: 30))
    }

    func testTwoDevicesReplaceTheSameName() async {
        let games = [Limits(), Limits(fail: 1), Limits(crash: 1)].flatMap { limits in
            [false, true].flatMap { twins in servers(limits) { $0.devices = 2; $0.twins = twins } }
        }
        await check(await Plays.random("Two devices", games, seconds: 20))
    }

    func testTheSourceOfAMoveThatCopiesFirst() async {
        let games = Server.allCases.flatMap { server in
            [Limits(), Limits(fail: 1), Limits(fail: 1, other: 1), Limits(fail: 1, other: 2)].map { Game(server: server, limits: $0, isSource: true) }
        }
        await check(await Plays.all("The source of a move", games))
    }

    /// The same plays with a mistake built in. Each one has to be caught.
    func testEachMistakeIsCaught() async {
        let few = [Limits(fail: 1), Limits(other: 1), Limits(crash: 1), Limits(fail: 1, other: 1), Limits(fail: 1, crash: 1), Limits(other: 1, crash: 1),
                   Limits(fail: 2), Limits(fail: 2, crash: 1), Limits(fail: 1, other: 2)]
        for mistake in Mistake.allCases {
            var caught: Result?
            for limits in few where caught == nil {
                var games = mistake.isAboutTheSource ? Server.allCases.map { Game(server: $0, limits: limits, isSource: true) } : servers(limits)
                for i in games.indices { games[i].mistake = mistake }
                for game in games where caught == nil {
                    let result = await Plays.run(game, Choices(), until: Date().addingTimeInterval(20), stopAtFirst: true)
                    if !result.wrong.isEmpty { caught = result }
                }
            }
            guard let caught else { XCTFail("NOT CAUGHT: \(mistake.rawValue)"); continue }
            print("caught: \(mistake.rawValue)\n" + (await caught.shortest(caught.wrong[0])))
        }
    }

    // MARK: Single courses

    private let day = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 23, minute: 41))!

    /// One Replace with a fixed course. Two bytes arrive under `.NX-up-10`.
    private final class Course: @unchecked Sendable {
        let world: World, place: Place
        var record: ReplaceRecord
        var now: Date
        init(_ server: Server, isFolder: Bool = false, newNumbers: Bool = false, at now: Date, asked change: (inout ServerLook) -> Void = { _ in }) {
            world = World(Game(server: server, isFolder: isFolder, newNumbers: newNumbers), Choices())
            place = Place(world, device: 1, turns: nil)
            var asked = world.fs[0].thing.look(server)
            change(&asked)
            record = .arriving(world.wanted, replacing: asked, hidden: ".NX-up-10")
            self.now = now
            place.begin(turn: 10, asked: asked, mine: World.new(10))
            world.approved[10] = (world.fs[0].thing, world.fs[0].thing.words, asked)
        }
        var app: ServerReplace { ServerReplace(record, at: place, clock: { self.now }, save: { self.record = $0 }) }
        @discardableResult func arrives(_ words: Words = World.new(10), bytes: Int64 = 2, kind: ServerLook.Kind? = nil) -> Thing {
            world.put(".NX-up-10", world.make(kind ?? (world.game.isFolder ? .folder : .file), bytes, 50, words))
        }
        func run() async throws -> ReplaceEnd { arrives(); var app = app; return try await app.run() }
        func lookAgain() async throws { var app = app; try await app.lookAgain() }
        var names: [String] { world.fs.map(\.name).sorted() }
    }

    func testWhatIsToldAtTheEnd() async throws {
        for server in Server.allCases {
            // Nothing in the way: the old file is gone, an old folder stays.
            var c = Course(server, at: day)
            var end = try await c.run()
            XCTAssertEqual(end, ReplaceEnd(how: .done))
            XCTAssertEqual(c.names, ["Letter.pdf"])
            XCTAssertEqual(c.record.state, .done)
            c = Course(server, isFolder: true, at: day)
            end = try await c.run()
            XCTAssertEqual(end, ReplaceEnd(how: .done, old: "Photos (replaced 2026-12-29 23.41)", oldStays: .folder))
            XCTAssertEqual(c.names, ["Photos", "Photos (replaced 2026-12-29 23.41)"])

            // Changed before the first look: nothing is replaced.
            c = Course(server, at: day)
            c.world.fs[0].thing.size = 9
            end = try await c.run()
            XCTAssertEqual(end, ReplaceEnd(how: .changedMeanwhile, new: "Letter 2.pdf"))
            XCTAssertEqual(c.names, ["Letter 2.pdf", "Letter.pdf"])

            // Changed after the new one has the name, right before the deletion.
            c = Course(server, at: day)
            c.world.script = { [world = c.world] request in
                if case let .rename(_, to, _) = request, to == "Letter.pdf" { world.fs.first { $0.name.hasPrefix(".NX-bak-") }?.thing.size = 9 }
                return nil
            }
            end = try await c.run()
            XCTAssertEqual(end, ReplaceEnd(how: .done, old: "Letter (replaced 2026-12-29 23.41).pdf", oldStays: .changed))

            // The server names no date: it can't show that the file is unchanged.
            c = Course(server, at: day) { $0.date = nil }
            c.world.fs[0].thing.date = .nan
            end = try await c.run()
            XCTAssertEqual(end.how, .changedMeanwhile)

            // The server refuses each step once.
            c = Course(server, at: day)
            c.world.script = { if case let .rename(from, _, _) = $0, from == "Letter.pdf" { return .refused }; return nil }
            end = try await c.run()
            XCTAssertEqual(end, ReplaceEnd(how: .refused, new: "Letter 2.pdf"))
            c = Course(server, at: day)
            c.world.script = { if case let .rename(_, to, _) = $0, to == "Letter.pdf" { return .refused }; return nil }
            end = try await c.run()
            XCTAssertEqual(end.how, .refused)
            XCTAssertEqual(c.record.state, .open, "the old one stands beside a free name")
            c.world.script = nil
            try await c.lookAgain()
            XCTAssertEqual(c.names, ["Letter 2.pdf", "Letter.pdf"].sorted())
            c = Course(server, at: day)
            c.world.script = { request in
                switch request { case .deleteFile, .deleteIf, .deleteOpen: return .refused; default: return nil }
            }
            end = try await c.run()
            XCTAssertEqual(end, ReplaceEnd(how: .done, old: "Letter (replaced 2026-12-29 23.41).pdf", oldStays: .refused))
            XCTAssertEqual(c.world.found, [])
        }
    }

    /// SMB on a disk with FAT or exFAT (a USB stick in a router, an external disk of a PC): a rename and time give a file another number.
    func testADiskThatNumbersItsFilesAnew() async throws {
        for afterAWhile in [false, true] {
            var c = Course(.smb, newNumbers: true, at: day)
            if afterAWhile { c.world.forgets() }
            var end = try await c.run()
            XCTAssertEqual(end, ReplaceEnd(how: .done))
            XCTAssertEqual(c.names, ["Letter.pdf"])
            c = Course(.smb, isFolder: true, newNumbers: true, at: day)
            if afterAWhile { c.world.forgets() }
            end = try await c.run()
            XCTAssertEqual(end, ReplaceEnd(how: .done, old: "Photos (replaced 2026-12-29 23.41)", oldStays: .folder))
            XCTAssertEqual(c.world.found, [])
        }
        let world = World(Game(server: .smb, isSource: true, newNumbers: true), Choices()), place = SourcePlace(world, shown: .smb)
        let before = world.find(world.wanted)!.look(.smb)
        place.before = before
        place.copied = world.find(world.wanted)!.words
        world.forgets()
        let gone = try await ServerReplace.removeSource(world.wanted, like: before, at: place)
        XCTAssertEqual(gone, .gone)
        XCTAssertEqual(world.found, [])
    }

    /// A folder that a WebDAV server moves only in part: everything is still there, and the notice names both places.
    func testAFolderThatIsMovedOnlyInPart() async throws {
        let c = Course(.webdav, isFolder: true, at: day)
        c.world.script = { if case .rename("Photos", _, _) = $0 { return .inPart }; return nil }
        let end = try await c.run(), aside = "Photos (replaced 2026-12-29 23.41)"
        XCTAssertEqual(end, ReplaceEnd(how: .notSure, old: aside, oldStays: .folder, new: "Photos 2", parts: ["Photos", aside]))
        XCTAssertEqual(c.names, ["Photos", aside, "Photos 2"].sorted())

        let d = Course(.webdav, isFolder: true, at: day)
        d.world.script = { if case let .rename(".NX-up-10", to, _) = $0, to == "Photos" { return .inPart }; return nil }
        let other = try await d.run()
        XCTAssertEqual(other.how, .notSure)
        XCTAssertEqual(other.parts, ["Photos 2", "Photos"], "a part that lay under a hidden name is named as it is called now")
    }

    /// Only the app's own unfinished file goes, right after its upload has failed.
    func testTheUnfinishedFile() async throws {
        for server in Server.allCases {
            func after(_ bytes: Int64, _ kind: ServerLook.Kind = .file, sent: Int64 = 1, all: Bool = false, refused: Bool = true) async throws -> (ReplaceEnd, [String]) {
                let c = Course(server, at: day)
                c.arrives(World.new(10, 0), bytes: bytes, kind: kind)
                var app = c.app
                let end = try await app.notArrived(sent: sent, all: all, refused: refused)
                return (end, c.names)
            }
            let kept = ["Letter (incomplete 2026-12-29 23.41).pdf", "Letter.pdf"]
            var (end, names) = try await after(1)
            XCTAssertEqual(end, ReplaceEnd(how: .notArrived))
            XCTAssertEqual(names, ["Letter.pdf"])
            (end, names) = try await after(1, refused: false)
            XCTAssertEqual(end, ReplaceEnd(how: .notSure))
            XCTAssertEqual(names, ["Letter.pdf"], "the last part was never sent, so the server certainly hasn't got everything")
            (end, names) = try await after(2, sent: 2, all: true, refused: false)
            XCTAssertEqual(end, ReplaceEnd(how: .notSure, new: kept[0]))
            XCTAssertEqual(names, kept, "everything was sent and only the answer is missing")
            (_, names) = try await after(2, sent: 2, all: true, refused: true)
            XCTAssertEqual(names, ["Letter.pdf"], "a clear no to the last part")
            (_, names) = try await after(5)
            XCTAssertEqual(names, kept, "more bytes than this upload has sent: another file has its name")
            (_, names) = try await after(1, .folder)
            XCTAssertEqual(names, ["Letter.pdf", "Letter.pdf (incomplete 2026-12-29 23.41)"], "a folder has its name")
            // Another file with no more bytes: nobody can tell. That is known issue 2.
            let c = Course(server, at: day)
            c.arrives(c.world.theirWord(), bytes: 1)
            var app = c.app
            _ = try await app.notArrived(sent: 1, all: false, refused: true)
            XCTAssertEqual(c.names, ["Letter.pdf"])
            print("\(server): another file with no more bytes under the upload's hidden name is deleted: known issue 2")
            // After a restart nothing is deleted.
            let d = Course(server, at: day)
            d.arrives(World.new(10, 0), bytes: 1)
            try await d.lookAgain()
            XCTAssertEqual(d.names, kept)
            XCTAssertEqual(d.record.notice, ReplaceNotice(name: "Letter.pdf", new: [kept[0]]))
        }
    }

    /// Ten minutes, then 30 days in which the hidden names are still looked for, also after the notice was seen.
    func testWhatTurnsUpLate() async throws {
        let c = Course(.sftp, at: day)
        var app = c.app
        let end = try await app.notArrived(sent: 2, all: true, refused: false)
        XCTAssertEqual(end, ReplaceEnd(how: .notSure))
        XCTAssertEqual(c.record.state, .open)
        XCTAssertTrue(ReplaceRecord.isTaken(".NX-UP-10", in: [c.record], ignoresCase: true))
        XCTAssertFalse(ReplaceRecord.isTaken(".NX-UP-10", in: [c.record], ignoresCase: false))
        c.now += 599
        try await c.lookAgain()
        XCTAssertEqual(c.record.state, .open)
        // A look without an answer closes nothing, and the ten minutes begin again.
        c.now += 1
        c.world.script = { if case .look = $0 { return .noAnswer }; return nil }
        do { try await c.lookAgain() } catch { XCTFail("\(error)") }
        XCTAssertEqual(c.record.state, .open)
        c.world.script = nil
        c.now += 600
        try await c.lookAgain()
        let closed = c.now
        XCTAssertEqual(c.record.state, .watching(since: closed))
        XCTAssertFalse(ReplaceRecord.isTaken(".NX-up-10", in: [c.record], ignoresCase: false), "while it only watches its names are free")
        c.record.seen()
        XCTAssertFalse(c.record.isOver(at: closed + 29 * 86_400))
        XCTAssertTrue(c.record.isOver(at: closed + 31 * 86_400))
        // On day 29 it is there after all.
        c.now = closed + 29 * 86_400
        c.arrives()
        c.world.script = { if case .rename = $0 { return .refused }; return nil }
        try await c.lookAgain()
        XCTAssertEqual(c.record.state, .open, "what turns up opens the record again")
        c.world.script = nil
        try await c.lookAgain()
        XCTAssertEqual(c.names, ["Letter (incomplete 2027-01-28 00.01).pdf", "Letter.pdf"].sorted())
        XCTAssertEqual(c.record.notice?.new, ["Letter (incomplete 2027-01-28 00.01).pdf"])
        XCTAssertFalse(c.record.isOver(at: closed + 900 * 86_400), "it stays until the notice was seen")
        // A name that is used again after the record is closed is left alone.
        c.record.seen()
        c.world.put("Letter (incomplete 2027-01-28 00.01).pdf", c.world.make(.file, 7, 7, c.world.theirWord()))
        let before = c.names
        try await c.lookAgain()
        XCTAssertEqual(c.names, before)
    }

    /// The old one gets back exactly the name that the server has listed.
    func testTheOldOneKeepsItsSpelling() async throws {
        let c = Course(.smb, at: day)
        let asked = c.world.fs[0].thing.look(.smb)
        c.record = .arriving("letter.PDF", replacing: asked, listedAs: "Letter.pdf", hidden: ".NX-up-10")
        c.world.script = { if case .rename(".NX-up-10", "letter.PDF", _) = $0 { return .refused }; return nil }
        _ = try await c.run()
        XCTAssertTrue(c.names.contains("Letter.pdf"))
        XCTAssertFalse(c.names.contains { $0.hasPrefix(".NX-") && $0 != ".NX-up-10" })
    }

    /// Some servers take less than the usual 255 bytes. What has arrived gets a shorter name then and doesn't stay hidden.
    func testANameThatIsTooLongForTheServer() async throws {
        let name = String(repeating: "ä", count: 90) + ".pdf"
        let c = Course(.sftp, at: day)
        c.record = .arriving(name, replacing: nil, hidden: ".NX-up-10")
        c.world.script = { if case let .rename(_, to, _) = $0, to.utf8.count > 143 { return .refused }; return nil }
        let end = try await c.run()
        XCTAssertEqual(end, ReplaceEnd(how: .refused, new: String(repeating: "ä", count: 68) + ".pdf"))
        XCTAssertFalse(c.names.contains { $0.hasPrefix(".NX-") })
    }

    /// Nothing was there at the start, and something is there at the end.
    func testNewThingsDontOverwriteAnything() async throws {
        let c = Course(.webdavByName, at: day)
        c.record = .arriving("Letter.pdf", replacing: nil, hidden: ".NX-up-10")
        let end = try await c.run()
        XCTAssertEqual(end, ReplaceEnd(how: .changedMeanwhile, new: "Letter 2.pdf"))
        XCTAssertEqual(c.world.find("Letter.pdf")?.words, c.world.old)
    }

    /// When the record can't be saved, nothing is sent.
    func testNothingIsSentWithoutARecord() async throws {
        let c = Course(.smb, at: day)
        c.arrives()
        c.world.script = { request in
            if case .look = request { return nil }
            XCTFail("sent: \(request)")
            return .refused
        }
        var app = ServerReplace(c.record, at: c.place, clock: { self.day }, save: { _ in throw CocoaError(.fileWriteOutOfSpace) })
        let end = try await app.run()
        XCTAssertEqual(end.how, .refused)
        XCTAssertEqual(c.names, [".NX-up-10", "Letter.pdf"])
    }

    // MARK: Names

    func testNames() {
        let at = "2026-12-29 23.41"
        func old(_ name: String, folder: Bool = false, _ number: Int = 1) -> String { ServerNames.visible(name, isFolder: folder, .replaced, at: day, number: number) }
        XCTAssertEqual(old("Photos", folder: true), "Photos (replaced \(at))")
        XCTAssertEqual(old("Photos.2026", folder: true, 2), "Photos.2026 (replaced \(at)) 2")
        XCTAssertEqual(old("Letter.pdf"), "Letter (replaced \(at)).pdf")
        XCTAssertEqual(old("Letter.pdf", 3), "Letter (replaced \(at)) 3.pdf")
        XCTAssertEqual(ServerNames.visible("Letter.pdf", isFolder: false, .incomplete, at: day), "Letter (incomplete \(at)).pdf")
        XCTAssertEqual(old("Mr. Smith"), "Mr. Smith (replaced \(at))", "an ending has no space")
        // A dot at the start would hide it.
        XCTAssertEqual(old(".work", folder: true), "work (replaced \(at))")
        XCTAssertEqual(old(".profile"), "profile (replaced \(at))")
        XCTAssertEqual(old("...", folder: true), "Old folder (replaced \(at))")
        XCTAssertEqual(old(".con.tar.gz"), "Old file (replaced \(at))", "never a name that Windows keeps for itself")
        XCTAssertEqual(old(".NX-notes.txt"), "NX-notes (replaced \(at)).txt")
        // 255 characters, pictures, Arabic, an ending that is too long.
        let family = "👨‍👩‍👧‍👦"
        for (name, ending) in [(String(repeating: "x", count: 251) + ".pdf", ".pdf"), (String(repeating: family, count: 20) + ".jpeg", ".jpeg"),
                               (String(repeating: "رسالة", count: 40) + ".docx", ".docx"), (String(repeating: "写真", count: 100), "")] {
            for number in [1, 27] {
                for shown in [old(name, number), ServerNames.visible(name, isFolder: false, .incomplete, at: day, number: number),
                              ServerNames.recovered(name, isFolder: false, id: UUID(), number: number)] {
                    XCTAssertLessThanOrEqual(shown.utf8.count, 140)
                    XCTAssertGreaterThan(shown.utf8.count, 140 - family.utf8.count)
                    XCTAssertTrue(shown.hasSuffix(ending))
                    XCTAssertFalse(shown.contains("\u{FFFD}"))
                    if name.hasPrefix(family) { XCTAssertEqual(shown.filter { $0 == Character(family) }.count, shown.filter { !$0.isASCII }.count, "whole characters") }
                }
            }
        }
        XCTAssertEqual(old("a." + String(repeating: "b", count: 200)), "Old file (replaced \(at))")
        XCTAssertEqual(ServerNames.visible("a." + String(repeating: "b", count: 200), isFolder: false, .incomplete, at: day, number: 2), "New file (incomplete \(at)) 2")
        let id = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000000")!
        XCTAssertEqual(ServerNames.recovered("Letter.pdf", isFolder: false, id: id), "Recovered-1A2B3C4D-Letter.pdf")
        XCTAssertEqual(ServerNames.recovered("Letter.pdf", isFolder: false, id: id, number: 2), "Recovered-1A2B3C4D-Letter 2.pdf")
        // Beside a free or a taken name, as with Keep both. A long name doesn't get longer.
        XCTAssertEqual(ServerNames.numbered("Letter.pdf", isFolder: false, 1), "Letter.pdf")
        XCTAssertEqual(ServerNames.numbered("Letter.pdf", isFolder: false, 2), "Letter 2.pdf")
        XCTAssertEqual(ServerNames.numbered("Photos.2026", isFolder: true, 2), "Photos.2026 2")
        for long in [String(repeating: "x", count: 251) + ".pdf", String(repeating: "写", count: 251) + ".pdf", String(repeating: "é", count: 125) + ".pdf"] {
            let second = ServerNames.numbered(long, isFolder: false, 2)
            XCTAssertTrue(second.hasSuffix(" 2.pdf"))
            XCTAssertLessThanOrEqual(second.utf8.count, long.utf8.count)
            XCTAssertLessThanOrEqual(second.utf16.count, max(140, long.utf16.count))
            XCTAssertLessThanOrEqual(ServerNames.numbered(long, isFolder: false, 2, short: true).utf8.count, 140)
        }
    }
}

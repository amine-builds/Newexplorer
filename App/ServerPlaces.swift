import Foundation

// Build 84: the four kinds of servers behind `ServerPlace`, and what a copy, a move and the text editor call to replace something
// on them. The five steps and the clean-up stand in `ServerReplace.swift`, the words in `ReplaceWords.swift`.

/// A folder on a server, as a Replace and the clean-up see it.
protocol ServerFolder: OperationDirectory, ServerPlace {
    var scope: OperationScope { get }
    /// How a record of an older version names the same folder, when it did that in another way.
    var olderScope: OperationScope? { get }
    /// The server's own words about its last clear no.
    var lastNo: String? { get }
    func path(of name: ServerName) -> String
    /// A folder in this one, or somewhere else on the same server.
    func scope(of folder: ServerName) -> OperationScope
}

extension ServerFolder {
    var olderScope: OperationScope? { nil }

    /// What the question is about when nobody else has said it: a look right before.
    func whatIsThere(_ name: String, asked: ServerLook?) async throws -> ServerLook? {
        if let asked { return asked }
        switch try await look(at: .here(name)) {
        case .nothing: return nil
        case let .thing(look): return look
        case .noAnswer: throw ExplorerError(ReplaceWords.cantLook(name))
        }
    }
}

extension ServerLook {
    /// From a list that has no more than this.
    init(_ entry: Entry) {
        self.init(kind: entry.isFolder ? .folder : .file, size: entry.isFolder ? nil : entry.bytes, date: entry.date?.timeIntervalSince1970)
    }
}

/// Kept beside a folder's requests, because `ServerAnswer` itself has no words.
final class ServerWords: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    var last: String? { lock.withLock { text } }
    func note(_ reply: ServerReply) -> ServerAnswer {
        if reply.answer == .refused { lock.withLock { text = reply.words } }
        return reply.answer
    }
}

extension SMBOperationDirectory: ServerFolder, @unchecked Sendable {
    var kind: ServerKind { .smb }
    var ignoresCase: Bool { true }
    var scope: OperationScope { .share(server, path) }
    func scope(of folder: ServerName) -> OperationScope { .share(server, path(of: folder)) }
    var lastNo: String? { words.last }

    func path(of name: ServerName) -> String {
        switch name {
        case let .here(name): return server.child(path, name)
        case let .path(whole): return whole
        }
    }
    func look(at name: ServerName) async throws -> ServerSight { await server.backend.look(atPath: path(of: name)) }
    func rename(_ from: ServerName, to name: String) async throws -> ServerAnswer {
        words.note(await server.backend.renameOnce(atPath: path(of: from), toPath: server.child(path, name)))
    }
    /// After a look of its own, and through the open file: the server's engine compares it once more itself.
    func delete(_ name: String, like seen: ServerLook) async throws -> ServerDeletion {
        await server.backend.deleteFile(atPath: server.child(path, name), like: seen)
    }
}

extension SFTPOperationDirectory: ServerFolder {
    var kind: ServerKind { .sftp }
    var ignoresCase: Bool { false }
    var scope: OperationScope { .sftp(session, path) }
    func scope(of folder: ServerName) -> OperationScope { .sftp(session, path(of: folder)) }
    var lastNo: String? { words.last }

    func path(of name: ServerName) -> String {
        switch name {
        case let .here(name): return session.child(path, name)
        case let .path(whole): return whole
        }
    }
    func look(at name: ServerName) async throws -> ServerSight { await session.look(atPath: path(of: name)) }
    func rename(_ from: ServerName, to name: String) async throws -> ServerAnswer {
        words.note(await session.renameOnce(at: path(of: from), to: session.child(path, name)))
    }
    func delete(_ name: String, like seen: ServerLook) async throws -> ServerDeletion {
        try await deleteAfterLook(name, like: seen) { await session.removeFileOnce(at: session.child(path, name)).answer }
    }
}

extension WebDAVOperationDirectory: ServerFolder {
    var kind: ServerKind { .webdav }
    /// A PC takes `Photos` and `photos` for the same name.
    var ignoresCase: Bool { session.capabilities.isCompanion }
    var scope: OperationScope { .webDAV(session, path) }
    func scope(of folder: ServerName) -> OperationScope { .webDAV(session, path(of: folder)) }
    var olderScope: OperationScope? { .olderWebDAV(session, path) }
    var lastNo: String? { words.last }

    func path(of name: ServerName) -> String {
        switch name {
        case let .here(name): return session.child(path, name)
        case let .path(whole): return whole
        }
    }
    func look(at name: ServerName) async throws -> ServerSight {
        let sight = await session.look(atPath: path(of: name))
        run.looked()
        return sight
    }
    func rename(_ from: ServerName, to name: String) async throws -> ServerAnswer {
        let reply = await session.moveOnce(from: path(of: from), to: session.child(path, name), mark: run.mark)
        if reply.answer != .done { run.wasRefused() }
        return words.note(reply)
    }
    /// With the version from the question, where the server names a strong one.
    func delete(_ name: String, like seen: ServerLook) async throws -> ServerDeletion {
        var status = 0
        let end = try await deleteAfterLook(name, like: seen) {
            let (reply, code) = await session.deleteOnce(atPath: session.child(path, name), version: seen.version, mark: run.mark)
            status = code
            if reply.answer != .done { run.wasRefused() }
            return reply.answer
        }
        guard end == .refused else { return end }
        // "The version isn't that one any more", and "nothing is there".
        return status == 412 ? .changed : status == 404 || status == 410 ? .gone : .refused
    }
}

/// No clear yes to the person's own rename or deletion on a WebDAV server: "will be done later" (202), "done in part" (207), every
/// other 2xx and every 5xx.
struct NoClearAnswer: LocalizedError {
    let inPart: Bool
    /// The server's own, when it has named a failure.
    var words: String?
    var errorDescription: String? { words ?? TransferUncertain().text }
}

/// The run of the PC in which the work has begun. After a restart of the PC no step is sent for the new run by itself: the PC refuses
/// it, then the app looks first, and only what the look shows is worked on with the new run.
final class CompanionRun: @unchecked Sendable {
    private let lock = NSLock()
    private var first: String?
    private var isRefused = false
    init(_ mark: String?) { first = mark }
    /// Nil: the session's own, the newest one.
    var mark: String? { lock.withLock { first } }
    func wasRefused() { lock.withLock { isRefused = true } }
    func looked() { lock.withLock { if isRefused { first = nil } } }
}

/// What an upload knows about its own bytes when it breaks off. As long as nothing else is said, the server may have got everything.
final class SentBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var value = (count: Int64(0), all: true, refused: false)
    /// `count`: no more than this has gone out. `all`: that may have been everything. `refused`: a clear no to a part, so the server
    /// certainly hasn't got everything.
    func set(_ count: Int64, all: Bool, refused: Bool = false) { lock.withLock { value = (count, all, refused) } }
    var now: (count: Int64, all: Bool, refused: Bool) { lock.withLock { value } }
}

/// Nothing was replaced, and the server has clearly said so.
struct ReplaceStopped: LocalizedError {
    let end: ReplaceEnd
    let errorDescription: String?
}

extension OperationRecovery {
    /// Something new arrives in a folder on a server, and replaces the thing that the question was about, if there was one.
    ///
    /// `inNewFolder`: the copy has just made this folder itself, so nothing can have the name, and nobody looks. The record stays all the
    /// same: when the connection breaks, it is the only one that knows the hidden name.
    /// `tell` takes the names that are left at the end. Without it the app's own notice says them.
    func arrive(_ name: String, replacing asked: ServerLook?, listedAs oldName: String? = nil, in folder: any ServerFolder,
                prefix: String = ".NX-", inNewFolder: Bool = false, tell: ((ReplaceEnd) -> Void)? = nil,
                upload: (String, SentBytes) async throws -> Void) async throws {
        if !inNewFolder { try await recover(in: folder.scope, directory: folder, duringACopy: true) }
        let hidden = prefix + UUID().uuidString
        let work = try start(.arriving(name, replacing: asked, listedAs: oldName, hidden: hidden), in: folder, inNewFolder: inNewFolder)
        let sent = SentBytes()
        do {
            try await upload(hidden, sent)
        } catch {
            let now = sent.now
            // The upload has its own words. A name that stays is told beside them.
            _ = try await finish(work, tell: tell, isUpload: true) {
                try await $0.notArrived(sent: now.count, all: now.all, refused: now.refused)
            }
            throw error
        }
        try check(await finish(work, tell: tell) { try await $0.run() }, name, wasAsked: asked != nil, in: folder)
    }

    /// A move inside the server: the new one stays at `source` until the old one has made room.
    func move(_ source: String, to name: String, replacing asked: ServerLook?, listedAs oldName: String? = nil,
              in folder: any ServerFolder, tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        try await recover(in: folder.scope, directory: folder, duringACopy: true)
        let work = try start(.moving(name, replacing: asked, listedAs: oldName, from: source), in: folder)
        try check(await finish(work, tell: tell) { try await $0.run() }, name, wasAsked: asked != nil, in: folder)
    }

    /// Is this name promised to a Replace that isn't settled yet? Then a second try gets another one.
    func isPromised(_ name: String, in folder: any ServerFolder) -> Bool {
        ReplaceRecord.isTaken(name, in: openReplaces(in: folder.scope), ignoresCase: folder.ignoresCase)
    }

    // MARK: One Replace

    private struct Work: Sendable {
        let id: UUID
        let replace: ServerReplace
        let folder: any ServerFolder
        let save: @Sendable (ReplaceRecord) throws -> Void
    }

    private func start(_ made: ReplaceRecord, in folder: any ServerFolder, inNewFolder: Bool = false) throws -> Work {
        let id = UUID(), scope = folder.scope, created = Date(), ignoresCase = folder.ignoresCase
        // Two copies that want the same name at the same time: the second one is refused.
        try hold(made.name, in: scope, ignoresCase: ignoresCase, by: id)
        do { try begin(OperationRecord(id: id, scope: scope, launch: launch, created: created, replace: made)) } catch {
            letGo(id)
            throw error
        }
        let save: @Sendable (ReplaceRecord) throws -> Void = { [self] record in
            try update(OperationRecord(id: id, scope: scope, launch: launch, created: created, replace: record))
        }
        return Work(id: id, replace: ServerReplace(made, at: folder, taken: { [self] name in
            ReplaceRecord.isTaken(name, in: openReplaces(in: scope, except: id), ignoresCase: ignoresCase)
        }, inNewFolder: inNewFolder, follow: { [self] in _ = moveRecords(.here($0), to: .here($1), in: folder) }, save: save), folder: folder, save: save)
    }

    private enum Finish { case end(ReplaceEnd), stopped, goesOn }

    /// The end runs on a task of its own, so Stop can't cut it off between two steps. Stop before the first change means that nothing
    /// begins. After it the copy waits two seconds for the end at most. What comes later is told in the app's own notice.
    private func finish(_ work: Work, tell: ((ReplaceEnd) -> Void)?, isUpload: Bool = false,
                        _ steps: @escaping @Sendable (inout ServerReplace) async throws -> ReplaceEnd) async throws -> Finish {
        let gate = ReplaceGate(), hasListener = tell != nil
        if Task.isCancelled { gate.stop() }
        let task = Task.detached { [self] in
            var replace = work.replace
            replace.mayBegin = { gate.begin(inAnyCase: $0) }
            // After Stop a file in this folder, or in the old one, may still wait for its last answer. A folder gets another name only
            // when that is over.
            let record = work.replace.record, old = !isUpload && record.asked?.kind == .folder ? record.oldName : nil
            let hidden = [record.hidden].compactMap { $0 }.map(ServerName.here)
            let names = hidden + [old.map(ServerName.here), record.source.map(ServerName.path)].compactMap { $0 }
            // Build 85: once it is stopped, only what has arrived under a hidden name still gets a name, so only that folder has to be free.
            // Otherwise two moves into each other's folder would wait for each other for ever.
            while !reserve((gate.endsHere ? hidden : names).map(work.folder.scope), by: work.id) { try? await Task.sleep(nanoseconds: 50_000_000) }
            do {
                let end = try await steps(&replace)
                // The words of an error have the names in them. Beside a yes, and beside the words of a failed upload, somebody has
                // to tell them. When nobody does, or nobody waits any more, they stay in the record for the app's own notice.
                let isHeard = gate.open()
                close(work, replace.record, end, isTold: isHeard && (hasListener || !end.needsListener && !isUpload),
                      // Build 85: also when nothing had begun and the name was free by then, so that the new one has got it after all.
                      isLate: !isHeard && (gate.hasBegun || end.how == .done))
                return end
            } catch {
                // Only in tests: the app has ended here.
                _ = gate.open()
                release(work.id)
                letGo(work.id)
                throw error
            }
        }
        await gate.wait()
        guard gate.isOpen else { return gate.hasBegun ? .goesOn : .stopped }
        let end = try await task.value
        if end.leavesNames, end.needsListener || isUpload { tell?(end) }
        return .end(end)
    }

    private func check(_ finish: Finish, _ name: String, wasAsked: Bool, in folder: any ServerFolder) throws {
        switch finish {
        case .stopped: throw CancellationError()
        case .goesOn: throw TransferUncertain(text: ReplaceWords.goesOn(name))
        case let .end(end):
            switch end.how {
            case .done: return
            case .stopped: throw CancellationError()
            case .changedMeanwhile, .refused:
                throw ReplaceStopped(end: end, errorDescription: ReplaceWords.stopped(name, end, wasAsked: wasAsked, server: folder.lastNo))
            case .notArrived, .notSure:
                throw TransferUncertain(names: ReplaceWords.names(end, of: name))
            }
        }
    }

    /// `isLate`: the copy has already said that the end isn't known yet. Then the end is told, also without a name that is left.
    private func close(_ work: Work, _ record: ReplaceRecord, _ end: ReplaceEnd, isTold: Bool, isLate: Bool) {
        defer { letGo(work.id) }
        var record = record
        if isLate || !isTold && end.leavesNames {
            let isNo = end.how == .refused || end.how == .changedMeanwhile
            record.notice = ReplaceNotice(name: record.name, old: end.old, new: [end.new].compactMap { $0 }, parts: end.parts,
                                          isDone: end.how == .done ? true : isLate && isNo ? false : nil, oldStays: end.oldStays,
                                          isLate: isLate ? true : nil)
            try? work.save(record)
        }
        var moved = follow(record, in: work.folder)
        if let source = record.source, end.how == .done { moved = moveRecords(.path(source), to: .here(record.name), in: work.folder) && moved }
        // Without space on the iPhone the records of the files stay behind. Then this one stays too, and the next look moves them.
        if moved, record.isOver(at: Date()) { finish(work.id) } else { release(work.id) }
        // Build 85: a notice about a file in there has waited until the folder has a name.
        if record.notice != nil || record.asksForNotices(in: work.folder, records()) {
            NotificationCenter.default.post(name: Self.itemsKept, object: self, userInfo: ["count": 1])
        }
    }

    /// A folder that arrives under a hidden name has its own files in it, and each of them has a record with that name in its path. Once
    /// the folder has a visible name, those that are still there go along with it.
    @discardableResult
    func follow(_ record: ReplaceRecord, in folder: any ServerFolder) -> Bool {
        guard let hidden = record.hidden, let name = record.visibleNew else { return true }
        return moveRecords(.here(hidden), to: .here(name), in: folder)
    }

    /// The same for a move inside the server when the answer got lost, or the app has ended: is the folder from `source` here now? As long
    /// as an old folder may have the wanted name, nobody can say that. Without a record in it nobody is asked. False: no answer.
    func followSource(_ record: ReplaceRecord, in folder: any ServerFolder) async -> Bool {
        guard let source = record.source, record.asked?.kind != .folder || record.filesAreAside == true else { return true }
        let old = folder.scope(of: .path(source))
        guard records().contains(where: { $0.scope.isInside(old) }) else { return true }
        guard let before = try? await folder.look(at: .path(source)), let now = try? await folder.look(at: .here(record.name)),
              before != .noAnswer, now != .noAnswer else { return false }
        if before == .nothing, case let .thing(look) = now, look.kind == .folder { return moveRecords(.path(source), to: .here(record.name), in: folder) }
        return true
    }

    /// The person gives something in this folder another name, or moves it here from another place on the same server. When it is a folder,
    /// the open records of the files in it go along, so that what is still hidden in there is found. As long as somebody is at work in
    /// there, it stays as it is.
    func takeAlong(_ from: ServerName, to name: String, in folder: any ServerFolder, _ change: () async throws -> Void) async throws {
        let id = UUID(), old = folder.scope(of: from), start = ProcessInfo.processInfo.systemUptime
        while !reserve([old], by: id) {
            guard ProcessInfo.processInfo.systemUptime - start < Double(ReplaceGate.patience) / 1e9 else {
                throw ExplorerError(ReplaceWords.isAtWork(from.last))
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        defer { letGo(id) }
        // After an error, and after an end of the app, the next look at this folder says where it is now (`followSource`).
        if records().contains(where: { $0.scope.isInside(old) }) {
            // Build 85: when that can't be written, nothing is renamed or moved. Otherwise nobody would find the files in there any more.
            do {
                try begin(OperationRecord(id: id, scope: folder.scope, launch: launch, created: Date(),
                                          replace: .moving(name, replacing: nil, from: folder.path(of: from))))
            } catch { throw ExplorerError(ReplaceWords.cantRemember(from.last), why: .phoneFull) }
        }
        do { try await change() } catch {
            release(id)
            throw error
        }
        // The record of this move stays when the others can't be written: the next look at this folder moves them.
        if moveRecords(from, to: .here(name), in: folder) { finish(id) } else { release(id) }
    }

    /// Every open record of something in the folder `from`, also further down, belongs to the folder `to` now. Build 85: so does a move whose
    /// answer got lost and that began in there. False: one of them couldn't be written, for example because the iPhone is full.
    func moveRecords(_ from: ServerName, to: ServerName, in folder: any ServerFolder) -> Bool {
        let old = folder.scope(of: from), new = folder.scope(of: to), before = folder.path(of: from), after = folder.path(of: to)
        return change { one in
            var now = one
            if let scope = one.scope.moved(old, to: new) { now.scope = scope }
            // Only further down: the record of the move of `from` itself keeps saying where it came from. And only a record of this server:
            // another one can have the same path.
            let parts = one.server?.source?.split(separator: "/").map(String.init) ?? [], above = before.split(separator: "/").count
            if let source = one.server?.source, one.scope.isOnServer(of: folder.scope), parts.count > above, folder.scope(of: .path(source)).isInside(old) {
                now.server?.source = ([after] + parts.dropFirst(above)).joined(separator: "/")
            }
            return now == one ? nil : (record: now, alone: now.server != one.server)
        }
    }
}

extension ReplaceEnd {
    /// Is there a name that the person has to know?
    var leavesNames: Bool { old != nil || new != nil || !parts.isEmpty }
    /// Is there no error whose words have the names in them?
    var needsListener: Bool { how == .done || how == .stopped }
}

/// Opens once: when the end is there, or two seconds after Stop. It also knows whether anything has begun by then.
final class ReplaceGate: @unchecked Sendable {
    static let patience: UInt64 = 2_000_000_000
    private let lock = NSLock()
    private var state = State.closed
    private var isStopped = false, isBegun = false
    private var waiting: CheckedContinuation<Void, Never>?
    private enum State { case closed, open, left }

    /// The end is there. False: nobody waits for it any more.
    func open() -> Bool { settle(.open) }
    var isOpen: Bool { lock.withLock { state == .open } }

    func stop() { lock.withLock { isStopped = true } }
    /// Stopped before the first change.
    var endsHere: Bool { lock.withLock { isStopped && !isBegun } }
    /// Right before the first change. After Stop nothing begins any more, unless it goes on in any case.
    func begin(inAnyCase: Bool) -> Bool {
        lock.withLock {
            guard inAnyCase || !isStopped else { return false }
            isBegun = true
            return true
        }
    }
    var hasBegun: Bool { lock.withLock { isBegun } }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { goOn in
                let isSettled = lock.withLock {
                    if state == .closed { waiting = goOn }
                    return state != .closed
                }
                if isSettled { goOn.resume() }
            }
        } onCancel: {
            stop()
            Task.detached { [self] in
                try? await Task.sleep(nanoseconds: Self.patience)
                _ = settle(.left)
            }
        }
    }

    private func settle(_ new: State) -> Bool {
        let (isFirst, goOn) = lock.withLock { () -> (Bool, CheckedContinuation<Void, Never>?) in
            guard state == .closed else { return (false, nil) }
            state = new
            defer { waiting = nil }
            return (true, waiting)
        }
        goOn?.resume()
        return isFirst
    }
}

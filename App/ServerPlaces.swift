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
    var lastNo: String? { words.last }

    private func path(of name: ServerName) -> String {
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
    var lastNo: String? { words.last }

    private func path(of name: ServerName) -> String {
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
    var olderScope: OperationScope? { .olderWebDAV(session, path) }
    var lastNo: String? { words.last }

    private func path(of name: ServerName) -> String {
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
    /// `inNewFolder`: the copy has just made this folder itself, so nothing can have the name, and the folder as a whole has the record.
    /// `tell` takes the names that are left at the end. Without it the app's own notice says them.
    func arrive(_ name: String, replacing asked: ServerLook?, listedAs oldName: String? = nil, in folder: any ServerFolder,
                prefix: String = ".NX-", inNewFolder: Bool = false, tell: ((ReplaceEnd) -> Void)? = nil,
                upload: (String, SentBytes) async throws -> Void) async throws {
        if !inNewFolder { try await recover(in: folder.scope, directory: folder, duringACopy: true) }
        let hidden = prefix + UUID().uuidString
        let work = try start(.arriving(name, replacing: asked, listedAs: oldName, hidden: hidden), in: folder, isRecorded: !inNewFolder)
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
        try check(try await finish(work, tell: tell) { try await $0.run() }, name, wasAsked: asked != nil, in: folder)
    }

    /// A move inside the server: the new one stays at `source` until the old one has made room.
    func move(_ source: String, to name: String, replacing asked: ServerLook?, listedAs oldName: String? = nil,
              in folder: any ServerFolder, tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        try await recover(in: folder.scope, directory: folder, duringACopy: true)
        let work = try start(.moving(name, replacing: asked, listedAs: oldName, from: source), in: folder, isRecorded: true)
        try check(try await finish(work, tell: tell) { try await $0.run() }, name, wasAsked: asked != nil, in: folder)
    }

    /// Is this name promised to a Replace that isn't settled yet? Then a second try gets another one.
    func isPromised(_ name: String, in folder: any ServerFolder) -> Bool {
        ReplaceRecord.isTaken(name, in: openReplaces(in: folder.scope), ignoresCase: folder.ignoresCase)
    }

    // MARK: One Replace

    private struct Work: Sendable {
        let id: UUID
        let replace: ServerReplace
        /// Nil inside a folder that the copy has just made itself.
        let save: (@Sendable (ReplaceRecord) throws -> Void)?
    }

    private func start(_ made: ReplaceRecord, in folder: any ServerFolder, isRecorded: Bool) throws -> Work {
        let id = UUID(), scope = folder.scope, created = Date(), ignoresCase = folder.ignoresCase
        guard isRecorded else {
            return Work(id: id, replace: ServerReplace(made, at: folder, inNewFolder: true, save: { _ in }), save: nil)
        }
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
        }, save: save), save: save)
    }

    /// The end runs on a task of its own, so Stop can't cut it off between two steps. After Stop the copy waits two seconds for it at
    /// most. What the end still finds out after that is told in the app's own notice.
    private func finish(_ work: Work, tell: ((ReplaceEnd) -> Void)?, isUpload: Bool = false,
                        _ steps: @escaping @Sendable (inout ServerReplace) async throws -> ReplaceEnd) async throws -> ReplaceEnd? {
        let gate = ReplaceGate(), hasListener = tell != nil
        let task = Task.detached { [self] in
            var replace = work.replace
            do {
                let end = try await steps(&replace)
                // The words of an error have the names in them. Beside a yes, and beside the words of a failed upload, somebody has
                // to tell them. When nobody does, or nobody waits any more, they stay in the record for the app's own notice.
                let isHeard = gate.open()
                close(work, replace.record, end, isTold: isHeard && (hasListener || end.how != .done && !isUpload))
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
        guard gate.isOpen else { return nil }
        let end = try await task.value
        if end.leavesNames, end.how == .done || isUpload { tell?(end) }
        return end
    }

    /// Nil: Stop was pressed, and the end isn't there yet.
    private func check(_ end: ReplaceEnd?, _ name: String, wasAsked: Bool, in folder: any ServerFolder) throws {
        guard let end else { throw CancellationError() }
        switch end.how {
        case .done: return
        case .changedMeanwhile, .refused:
            throw ReplaceStopped(end: end, errorDescription: ReplaceWords.stopped(name, end, wasAsked: wasAsked, server: folder.lastNo))
        case .notArrived, .notSure:
            throw TransferUncertain(names: ReplaceWords.names(end, of: name))
        }
    }

    private func close(_ work: Work, _ record: ReplaceRecord, _ end: ReplaceEnd, isTold: Bool) {
        defer { letGo(work.id) }
        guard let save = work.save else { return }
        var record = record
        if !isTold, end.leavesNames {
            record.notice = ReplaceNotice(name: record.name, old: end.old, new: [end.new].compactMap { $0 }, parts: end.parts,
                                          isDone: end.how == .done ? true : nil, oldStays: end.oldStays)
            try? save(record)
        }
        if record.isOver(at: Date()) { finish(work.id) } else { release(work.id) }
        if record.notice != nil { NotificationCenter.default.post(name: Self.itemsKept, object: self, userInfo: ["count": 1]) }
    }
}

extension ReplaceEnd {
    /// Is there a name that the person has to know?
    var leavesNames: Bool { old != nil || new != nil || !parts.isEmpty }
}

/// Opens once: when the end is there, or two seconds after Stop.
final class ReplaceGate: @unchecked Sendable {
    static let patience: UInt64 = 2_000_000_000
    private let lock = NSLock()
    private var state = State.closed
    private var waiting: CheckedContinuation<Void, Never>?
    private enum State { case closed, open, left }

    /// The end is there. False: nobody waits for it any more.
    func open() -> Bool { settle(.open) }
    var isOpen: Bool { lock.withLock { state == .open } }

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

import SwiftUI

/// Build 81: "Archive password" comes over the list it is about, and only then something happens: the archive opens, a locked
/// file opens, or a copy starts. It keeps the archive that is being opened, so nothing makes a second one for the password.
struct ArchiveQuestion: Identifiable {
    let id = UUID()
    let ref: ArchiveRef
    /// The rows that need the password. None stand for the archive itself.
    let rows: [Entry]
    /// This row shows a spinner while the password is tried.
    let spinner: String?
    let message: String
    /// What comes next opens a page of its own: a file, or the share sheet. iOS would lose it under another page.
    var opensPage = false
    var interrupted: (@MainActor () -> Void)? = nil
    /// What comes after the right password.
    let next: @MainActor () -> Void
}

/// The files that the viewer swipes through, the one it begins with, and where they are.
typealias ViewerFiles = (items: [Entry], start: Int, source: Location)

/// What "Send" copies, and where to.
struct SendPlan {
    let items: [Entry]
    let origin: Location
    let homes: [String: Location]
    let destination: Location
}

extension Pane {
    /// Something else opens here: an archive that is still being read doesn't open any more, and its question doesn't come.
    func dropOpening() {
        opening = UUID()
        if waitingRow != nil { waitingRow = nil }
        if archiveQuestion != nil { archiveQuestion = nil }
    }

    /// A tap on an archive in the list, or on a search result (then `folder` is the folder it is in).
    func openArchive(_ row: Entry, at url: URL, from folder: Location? = nil) {
        guard waitingRow != row.id else { return }
        let ref = ArchiveRef(url: url, parent: folder ?? location)
        // Set here and not in the task, so a second tap finds it.
        dropOpening()
        if row.inCloud || ref.isSevenZip { waitingRow = row.id }
        let ticket = opening
        Task { await openArchive(ref, ticket: ticket, fromRowID: folder == nil ? row.id : nil, inCloud: row.inCloud ? row.name : nil) }
    }
    /// An archive from another app.
    func openArchive(_ ref: ArchiveRef) async {
        dropOpening()
        await openArchive(ref, ticket: opening, fromRowID: nil, inCloud: nil)
    }
    /// The one way into an archive. The list of a 7z is read first, while the folder stays on the screen, because it may need
    /// the password. Every other problem stands on the archive's own page.
    private func openArchive(_ ref: ArchiveRef, ticket: UUID, fromRowID: String?, inCloud name: String?) async {
        if let name {
            do {
                try await Task.detached {
                    try? Files.fm.startDownloadingUbiquitousItem(at: ref.url)
                    try Files.read(ref.url) { _ in }
                }.value
            } catch {
                guard opening == ticket else { return }
                waitingRow = nil
                info = "Couldn’t download \(name). \(NXProblem.text(error, doing: .openFile, at: .icloud))"
                return
            }
        }
        let open: @MainActor () -> Void = { [weak self] in
            Task { await self?.open(.archive(ref, ""), fromRowID: fromRowID) }
        }
        if ref.isSevenZip {
            do {
                _ = try await Task.detached { try ref.items() }.value
            } catch let locked as ArchivePasswordError {
                guard opening == ticket else { return }
                let row = waitingRow
                waitingRow = nil
                archiveQuestion = ArchiveQuestion(ref: ref, rows: [], spinner: row, message: NXProblem.text(locked, doing: .openFolder, at: .archive), next: open)
                return
            } catch {}
        }
        guard opening == ticket else { return }
        await self.open(.archive(ref, ""), fromRowID: fromRowID)
    }

    /// The question of the error page: "Enter archive password…" and "Try again" keep the archive they are about.
    func askForPassword(of ref: ArchiveRef, message: String) {
        dropOpening()
        archiveQuestion = ArchiveQuestion(ref: ref, rows: [], spinner: nil, message: message) { [weak self] in
            Task { await self?.refresh() }
        }
    }

    /// Does `next` at once. With locked files of a 7z among the rows, or a folder with one in it, the password comes first.
    func withPassword(for rows: [Entry], opensPage: Bool = false, interrupted: (@MainActor () -> Void)? = nil, then next: @escaping @MainActor () -> Void) {
        guard case let .archive(ref, _) = location else { next(); return }
        switch ref.access(for: rows) {
        case .ready: next(); return
        case .refresh:
            dropOpening()
            info = NXProblem.hint(ArchiveRef.refreshMessage, doing: .openFile, at: .archive, why: .changed)
            return
        case .password: break
        }
        dropOpening()
        let what = rows.count == 1 && !rows[0].isFolder ? "“\(rows[0].name)” is password-protected." : "Some of these files are password-protected."
        archiveQuestion = ArchiveQuestion(ref: ref, rows: rows, spinner: rows.first?.id,
                                          message: "\(what) Enter the password of “\(ref.name)”.", opensPage: opensPage, interrupted: interrupted, next: next)
    }

    /// A tap on a file. What the viewer shows is settled before the password, because a search can change the list while the password
    /// is tried.
    func view(_ row: Entry, open: @escaping @MainActor (ViewerFiles) -> Void) {
        let files = viewerFiles(for: row)
        withPassword(for: [row], opensPage: true) { open(files) }
    }
    /// "Copy", "Cut" and "Share". What they are about is settled before the password too: the ticks can change, and a search can end.
    func take(_ rows: [Entry], move: Bool = false, opensPage: Bool = false, then: @escaping @MainActor (Shelf) -> Void) {
        let taken = Shelf(from: location, items: rows, move: move, homes: found == nil ? [:] : homes)
        withPassword(for: rows, opensPage: opensPage) { then(taken) }
    }

    /// Every way of "Send" comes here: the button, the swipe, a drop, and Compare & Sync. Locked files ask for the password first,
    /// and where they go is settled before that, because the other pane can show another folder by then. False: they can't go there.
    func send(_ rows: [Entry], to target: Pane, notice: (@MainActor (String) -> Void)? = nil, start: @escaping @MainActor (SendPlan) -> Void) -> Bool {
        guard canSend(rows, to: target) else { return false }
        let plan = SendPlan(items: rows, origin: location, homes: found == nil ? [:] : homes, destination: target.location)
        withPassword(for: rows, interrupted: { [weak self] in
            let words = "Send stopped because another item opened. Nothing was sent. Select the files and try again."
            if let notice { notice(words) } else { self?.info = words }
        }) { start(plan) }
        return true
    }

    /// "Open" in the question. A wrong password asks again, and nothing has happened. After the right one it goes on when nothing lies
    /// over the list any more (`isCovered`), because a file that opens before that can get lost. What still lies there after 3 seconds
    /// is something else that was opened: then a file or the share sheet (`opensPage`) doesn't open any more, and the next tap doesn't
    /// ask again. Everything else goes on, so a copy still starts.
    func answer(_ question: ArchiveQuestion, with password: String, isCovered: @escaping @MainActor () -> Bool = { false }) {
        dropOpening()
        waitingRow = question.spinner
        let ticket = opening, ref = question.ref, rows = question.rows
        guard ref.access(for: rows) != .refresh else {
            waitingRow = nil
            info = NXProblem.hint(ArchiveRef.refreshMessage, doing: .openFolder, at: .archive, why: .changed)
            return
        }
        Task {
            var problem: Error?
            do { try await Task.detached { try ref.unlock(with: password, for: rows) }.value } catch { problem = error }
            if problem == nil {
                for _ in 0..<60 where opening == ticket && isCovered() { try? await Task.sleep(nanoseconds: 50_000_000) }
                if question.opensPage && opening == ticket && isCovered() { dropOpening() }
            }
            guard opening == ticket else {
                question.interrupted?()
                return
            }
            waitingRow = nil
            if problem is ArchivePasswordError {
                archiveQuestion = ArchiveQuestion(ref: ref, rows: rows, spinner: question.spinner,
                                                  message: NXProblem.text(ArchivePasswordError.wrong, doing: .openFolder, at: .archive), opensPage: question.opensPage,
                                                  interrupted: question.interrupted, next: question.next)
            } else if let problem {
                let words = "Couldn’t open \(ref.name). \(NXProblem.text(problem, doing: .openFolder, at: .archive))"
                if message == nil { info = words } else { message = words }
            } else {
                // The previews of locked pictures can come now.
                objectWillChange.send()
                question.next()
            }
        }
    }
}

extension View {
    /// Asks for the password of a 7z in this pane. `hasPage`: the pane has opened a page, for example a file.
    func archivePasswordQuestion(_ pane: Pane, hasPage: Bool = false) -> some View {
        modifier(ArchivePasswordQuestion(pane: pane, hasPage: hasPage))
    }
}

private struct ArchivePasswordQuestion: ViewModifier {
    @ObservedObject var pane: Pane
    let hasPage: Bool
    @State private var place = QuestionPlace()
    /// The question that iOS shows now.
    @State private var shown: ArchiveQuestion?
    @State private var password = ""

    private var isShown: Binding<Bool> {
        Binding(get: { shown != nil }, set: { open in
            guard !open else { return }
            if let shown, pane.archiveQuestion?.id == shown.id { pane.archiveQuestion = nil }
            shown = nil
        })
    }
    /// iOS loses a question that comes while a page or the question before it is still closing, for example the page with
    /// "Browse archive". So it waits for that. A page that stays is something else that was opened: then the question goes.
    @MainActor private func ask() async {
        shown = nil
        guard let question = pane.archiveQuestion else { return }
        var stays = 0
        repeat {
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled else { return }
            stays = place.isUnderPage ? stays + 1 : 0
            if stays > 40 { pane.dropOpening(); return }
        } while place.over != .nothing
        password = ""
        shown = question
    }
    func body(content: Content) -> some View {
        content
            .background { QuestionPlace.Marker(place: place).accessibilityHidden(true).allowsHitTesting(false) }
            .task(id: pane.archiveQuestion?.id) { await ask() }
            .onChange(of: hasPage) { _, opened in if opened { pane.dropOpening() } }
            .alert("Archive password", isPresented: isShown, presenting: shown) { question in
                // Not a password of an account: iOS's bubble with a saved one lay over "Open" and got the tap.
                SecureField("Password", text: $password).textContentType(.oneTimeCode)
                Button("Open") {
                    let typed = password
                    password = ""
                    pane.answer(question, with: typed) { place.over != .nothing }
                }
                Button("Cancel", role: .cancel) { password = "" }
            } message: { question in
                Text(question.message)
            }
    }
}

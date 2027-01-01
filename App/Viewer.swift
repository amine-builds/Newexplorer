import SwiftUI
import QuickLook
import AVKit
import AVFoundation
import Photos
import UniformTypeIdentifiers

// Set while the viewer is open; the pane refreshes afterwards if files were downloaded or edited.
final class ViewerOutcome {
    var downloaded = false
    var modified = false
}

struct ViewerRequest: Identifiable {
    let id = UUID()
    // The files of the pane's list, in the order shown, so the viewer can swipe through them.
    let items: [Entry]
    let start: Int
    let source: Location
    let outcome: ViewerOutcome
}

@MainActor
final class ViewerModel: ObservableObject {
    let items: [Entry]
    let source: Location
    private let outcome: ViewerOutcome
    @Published var index: Int
    @Published var revision = UUID()
    @Published private(set) var downloadedIDs = Set<String>()
    private var workspaces: [URL] = []
    private var prepared: [String: URL] = [:]
    /// Build 74: remote text files that can be edited, with the state they had when downloaded.
    private var remoteTargets: [String: RemoteTextTarget] = [:]
    private var inFlight: [String: Task<URL, Error>] = [:]
    private var activeMeters: [String: TransferMeter] = [:]
    private var closed = false
    /// Build 75 (NX075-06): the local server remote audio and video play through, made on first use.
    private var mediaProxy: RemoteMediaProxy?

    init(_ request: ViewerRequest) {
        items = request.items
        source = request.source
        outcome = request.outcome
        index = min(max(request.start, 0), max(request.items.count - 1, 0))
    }

    var current: Entry { items[index] }
    private var isPhotos: Bool { if case .photos = source { return true }; return false }
    private var isRemoteOrStaged: Bool {
        switch source {
        case .share, .sftp, .webdav, .archive, .photos: return true
        default: return false
        }
    }

    // The folder a file sits in on disk. Photos and archive items have none.
    func sourceFolder(for entry: Entry) -> URL? {
        switch source {
        case .photos, .archive, .share, .sftp, .webdav: return nil
        default: return source.fileURL(for: entry)?.deletingLastPathComponent()
        }
    }
    func whereText(for entry: Entry) -> String {
        switch source {
        case let .photos(folder): return "Photos · " + (folder?.title ?? "All")
        case let .archive(ref, inner): return inner.isEmpty ? ref.name : ref.name + " / " + inner
        case .selectedFiles: return source.fileURL(for: entry)?.deletingLastPathComponent().lastPathComponent ?? source.title
        default: return source.title
        }
    }

    func page(_ index: Int) -> PageController {
        let entry = items[index]
        let cancelHidden = CADReader.handles(entry.name) || SCADDocument.handles(entry.name) || isRemoteOrStaged || entry.inCloud
        return PageController(index: index, cancelWhenHidden: cancelHidden) { [weak self] in
            guard let self else { return .failure("") }
            // Build 85: only the page on the screen counts as a file that was opened; the ones beside it load ahead.
            let began = ProcessInfo.processInfo.systemUptime, parts = NXParts()
            do {
                let content = try await NXParts.$current.withValue(parts) { try await self.content(for: entry) }
                if case var .picture(picture) = content {
                    picture.place = .of(self.source)
                    return .picture(picture)
                }
                if self.index == index { NXStep.ended(.openFile, at: .of(self.source), kind: content.word, began: began, parts: parts) }
                return content
            }
            catch is CancellationError { return .failure("") }
            catch { return .failure(NXProblem.text(error, doing: .viewer, at: .of(self.source))) }
        }
    }

    private func content(for entry: Entry) async throws -> PageContent {
        #if DEBUG
        if let page = DebugScreens.page(for: entry) { return page }
        #endif
        if isPhotos { return try await photoContent(entry) }
        if let streamed = try await streamedMedia(for: entry) { return streamed }
        if let picture = progressivePicture(for: entry) { return .picture(picture) }
        let url = try await NXParts.measure(.load) { try await file(for: entry) }
        // In a folder with neighbours, use the same swipe and zoom handling as Photos.
        // A one-item preview still gets Quick Look, as do unsupported or animated images.
        if items.count > 1, case .folder = source,
           ["png", "jpg", "jpeg", "jpe"].contains(url.pathExtension.lowercased()) {
            try Task.checkCancellation()
            let still = await Task.detached(priority: .userInitiated) {
                try? Files.read(url) { BoundedImage.localStill($0) }
            }.value
            try Task.checkCancellation()
            if let still {
                if !still.needsOriginal { return .image(still.preview) }
                return .picture(ProgressivePicture(placeholder: nil, preview: { _ in still.preview }, original: {
                    try await BoundedImage.decode(url: url, maxPixels: BoundedImage.originalPixels)
                }))
            }
        }
        // DXF drawings open in Newexplorer's own drawing viewer; pictures they use are looked for next to them.
        if DXFDrawing.handles(url.lastPathComponent) {
            let drawing = try await Task.detached(priority: .userInitiated) { try DXFDrawing.load(url) }.value
            return .drawing(drawing, sourceFolder(for: entry))
        }
        // OpenSCAD (.scad) files open in the 3D + Code + Customizer + STEP/STL export view.
        if SCADDocument.handles(url.lastPathComponent) {
            let folder = sourceFolder(for: entry)
            let target = editableTarget(for: entry)
            let doc = try await Task.detached(priority: .userInitiated) { try PlainTextFile.load(url) }.value
            let parameters = SCADDocument.parseParameters(in: doc.text)
            let cancellation = try CADCancellation()
            var rendered: SCADRenderOutput?
            var renderError: String?
            do {
                rendered = try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await Task.detached(priority: .userInitiated) {
                        try SCADDocument.evaluate(source: doc.text, folder: folder, cancellation: cancellation)
                    }.value
                } onCancel: { cancellation.cancel() }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                renderError = NXProblem.text(error, doing: .scad, at: .of(source))
            }
            let payload = SCADPagePayload(
                fileURL: url,
                sourceFolder: folder,
                editableTarget: target,
                document: doc,
                parameters: parameters,
                initialOutput: rendered,
                initialError: renderError,
                onRecordModified: { [weak self] in self?.outcome.modified = true }
            )
            return .scad(payload)
        }
        // Sliced Bambu Studio / OrcaSlicer files (.gcode.3mf) open in the G-code viewer, one plate at a time.
        if SlicedThreeMF.isSlicedName(url.lastPathComponent),
           let opened = try? await Task.detached(priority: .userInitiated, operation: { () -> SlicedThreeMF.Opened? in
               try SlicedThreeMF.open(url)
           }).value {
            let extras = GCodeViewExtras(partialCode: opened.first.partialCode, plates: opened.plates, plate: opened.plates.first,
                                         loadPlate: { plate in
                                             try await Task.detached(priority: .userInitiated) {
                                                 try SlicedThreeMF.loadPlate(url, plate: plate)
                                             }.value
                                         })
            return .gcode(opened.first.document, opened.first.model, extras)
        }
        // STL, OBJ, 3MF, STEP and IGES models open in the 3D view.
        if Model3DFile.handles(url.lastPathComponent) {
            let cancellation = CADReader.handles(url.lastPathComponent) ? try CADCancellation() : nil
            let model = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await Task.detached(priority: .userInitiated) {
                    try Model3DFile.load(url, cancellation: cancellation)
                }.value
            } onCancel: { cancellation?.cancel() }
            return .model(model, sourceFolder(for: entry))
        }
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .audiovisualContent) {
            return .video(AVPlayerItem(url: url))
        }
        if MarkdownDocument.handles(url.lastPathComponent) {
            let folder = sourceFolder(for: entry)
            if let rendered = try? await Task.detached(priority: .userInitiated, operation: { () -> (PlainTextDocument, String) in
                let doc = try PlainTextFile.load(url)
                let html = MarkdownDocument.renderHTML(doc.text, sourceFolder: folder)
                return (doc, html)
            }).value {
                return .markdown(rendered.0, rendered.1)
            }
        }
        // G-code of any size: files over 10 MB are read in pieces and the Code tab shows their beginning.
        if GCodeDocument.handles(url.lastPathComponent),
           let loaded = try? await Task.detached(priority: .userInitiated, operation: { try GCodeFileLoader.load(url) }).value {
            return .gcode(loaded.document, loaded.model, GCodeViewExtras(partialCode: loaded.partialCode))
        }
        if PlainTextFile.handles(url.lastPathComponent),
           let doc = try? await Task.detached(priority: .userInitiated, operation: { try PlainTextFile.load(url) }).value {
            return .text(doc, PlainTextFile.isMonospaced(url.lastPathComponent), url.lastPathComponent)
        }
        return .file(url)
    }

    /// Build 75 (NX075-06): remote audio and video play through a local proxy that reads only the parts the
    /// player asks for, so a file larger than the iPhone's free space still plays and seeks, and nothing is
    /// downloaded first. A server or engine that can't read part of a file falls back to the download below,
    /// which also reports a missing file as before.
    private func streamedMedia(for entry: Entry) async throws -> PageContent? {
        guard !entry.isFolder, !closed else { return nil }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        // Build 75 review (FIX-12): MKV, DTS, AVI, WMV, FLV and WebM can't be played here, so a remote one
        // shows the message and Save to iPhone at once instead of being downloaded whole first.
        if StreamProblem.unplayableExtensions.contains(ext), try mediaSource(for: entry) != nil {
            return .unplayable({ [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.file(for: entry)
            })
        }
        guard let type = UTType(filenameExtension: ext),
              type.conforms(to: .audiovisualContent),
              let source = try mediaSource(for: entry) else { return nil }
        let proxy: RemoteMediaProxy
        if let existing = mediaProxy {
            proxy = existing
        } else {
            proxy = RemoteMediaProxy()
            mediaProxy = proxy
        }
        do {
            let url = try await proxy.url(for: source, name: entry.name)
            try Task.checkCancellation()
            let save: () async throws -> URL = { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.file(for: entry)
            }
            return .stream(url, save)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    /// Pictures the viewer shows in three steps (NX075-07). GIFs stay with Quick Look, which animates them.
    nonisolated static let progressiveExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "heic", "heif", "png", "tif", "tiff", "bmp", "webp", "avif", "dng",
    ]

    /// Build 75 (NX075-07): a picture on a PC or server shows the grid's thumbnail at once, then a screen-size
    /// picture, then the original only when it's asked for. In a NewExplorer Companion folder the PC makes the
    /// screen-size picture, so the file isn't sent whole; on a share, an SFTP server or a plain WebDAV
    /// server the file is read and decoded at screen size, so a 48 MP photo never becomes a full-size bitmap.
    /// Share, Save, Send and Info use `file(for:)`, the original file as it is.
    private func progressivePicture(for entry: Entry) -> ProgressivePicture? {
        guard !entry.isFolder, !closed,
              Self.progressiveExtensions.contains((entry.name as NSString).pathExtension.lowercased()) else { return nil }
        let version: String
        var companion: (session: WebDAVSession, path: String)?
        switch source {
        case let .webdav(session, folder):
            guard let name = try? safeName(entry.name) else { return nil }
            version = Thumbnail.remoteVersion(session, path: session.child(folder, entry.name), row: entry)
            if session.capabilities.supportsPreview { companion = (session, session.child(folder, name)) }
        case .share, .sftp:
            version = Thumbnail.fetchedVersion(place: source.addressText, row: entry)
        default:
            return nil
        }
        let found = companion
        let preview: @MainActor (Int) async throws -> UIImage = { [weak self] side in
            if let found, let data = try await found.session.preview(atPath: found.path, maxPixels: side) {
                return try await BoundedImage.decode(data: data, maxPixels: side)
            }
            guard let self else { throw CancellationError() }
            let url = try await self.file(for: entry)
            return try await BoundedImage.decode(url: url, maxPixels: side)
        }
        let original: @MainActor () async throws -> UIImage = { [weak self] in
            guard let self else { throw CancellationError() }
            let url = try await self.file(for: entry)
            return try await BoundedImage.decode(url: url, maxPixels: BoundedImage.originalPixels)
        }
        return ProgressivePicture(placeholder: Thumbnail.cached(version: version), preview: preview, original: original,
                                  previewReadsWholeFile: found == nil)
    }

    private func mediaSource(for entry: Entry) throws -> (any RemoteByteSource)? {
        let name = try safeName(entry.name)
        switch source {
        case let .share(server, path):
            return SMBByteSource(backend: server.backend, path: server.child(path, name))
        case let .sftp(session, path):
            return SFTPByteSource(session: session, path: session.child(path, name))
        case let .webdav(session, path):
            return WebDAVByteSource(session: session, path: session.child(path, name))
        default:
            return nil
        }
    }

    // Photos show as Photos shows them: the edited version, and a Live Photo as its still image.
    private func photoContent(_ entry: Entry) async throws -> PageContent {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [entry.id], options: nil).firstObject else {
            throw ExplorerError("This photo is no longer available.", why: .notFound)
        }
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            let item: AVPlayerItem = try await withCheckedThrowingContinuation { continuation in
                PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, info in
                    if let item { continuation.resume(returning: item) }
                    else { continuation.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? ExplorerError("Photos could not supply this video.")) }
                }
            }
            return .video(item)
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        let image: UIImage = try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 4096, height: 4096),
                                                  contentMode: .aspectFit, options: options) { image, info in
                if let image { continuation.resume(returning: image) }
                else { continuation.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? ExplorerError("Photos could not supply this photo.")) }
            }
        }
        return .image(image)
    }

    // A local file for the item: the file on disk, unpacked from an archive, or exported from Photos.
    // Deduplicates concurrent requests (e.g. Info/Share while loading) and supports cancellation.
    func file(for entry: Entry) async throws -> URL {
        if let ready = prepared[entry.id] { return ready }
        guard !closed else { throw CancellationError() }
        if let existing = inFlight[entry.id] {
            return try await existing.value
        }
        let meter = TransferMeter()
        activeMeters[entry.id] = meter
        let source = self.source
        let task = Task<URL, Error> { @MainActor in
            defer {
                inFlight.removeValue(forKey: entry.id)
                activeMeters.removeValue(forKey: entry.id)
            }
            let url: URL
            switch source {
            case let .archive(ref, _):
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                url = try await withTaskCancellationHandler {
                    try await Task.detached {
                        let result = try ArchiveTools.unpack(entry, from: ref, into: folder, meter: meter)
                        try? CopyCleanup.shared.finished(folder.deletingLastPathComponent())
                        return result
                    }.value
                } onCancel: { meter.cancel() }
            case .photos:
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                url = try await withTaskCancellationHandler {
                    try await PhotosAccess.export(entry, into: folder, meter: meter)
                } onCancel: { meter.cancel() }
            case let .share(server, path):
                // A file on a Windows share is downloaded once, then opens like any other file.
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(try safeName(entry.name))
                try await withTaskCancellationHandler {
                    try await Transfer.download(entry, server: server, from: path, to: target, meter: meter)
                } onCancel: { meter.cancel() }
                url = target
            case let .sftp(session, path):
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(try safeName(entry.name))
                if Self.mayEditRemotely(entry) {
                    let remote = RemoteTextTarget.sftp(session: session, folder: path, name: try safeName(entry.name))
                    await remote.open()
                    remoteTargets[entry.id] = remote
                }
                try await withTaskCancellationHandler {
                    try await Transfer.downloadSFTP(entry, session: session, from: path, to: target, meter: meter)
                } onCancel: { meter.cancel() }
                await remoteTargets[entry.id]?.downloaded(target)
                url = target
            case let .webdav(session, path):
                let folder = try workspace().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(try safeName(entry.name))
                if Self.mayEditRemotely(entry) {
                    let remote = RemoteTextTarget.webDAV(session: session, folder: path, name: try safeName(entry.name))
                    await remote.open()
                    remoteTargets[entry.id] = remote
                }
                try await withTaskCancellationHandler {
                    try await Transfer.downloadWebDAV(entry, session: session, from: path, to: target, meter: meter)
                } onCancel: { meter.cancel() }
                await remoteTargets[entry.id]?.downloaded(target)
                url = target
            default:
                guard let local = source.fileURL(for: entry) else { throw ExplorerError("“\(entry.name)” can’t be opened here.", why: .damaged) }
                if entry.inCloud && !downloadedIDs.contains(entry.id) {
                    // A coordinated read waits for iCloud to download the file.
                    try await Task.detached {
                        try? Files.fm.startDownloadingUbiquitousItem(at: local)
                        try Files.read(local) { _ in }
                    }.value
                    outcome.downloaded = true
                    downloadedIDs.insert(entry.id)
                }
                url = local
            }
            guard !closed, !meter.isCancelled else { throw CancellationError() }
            prepared[entry.id] = url
            downloadedIDs.insert(entry.id)
            return url
        }
        inFlight[entry.id] = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            meter.cancel()
            task.cancel()
        }
    }

    // What Send copies. A photo or archive file already prepared for viewing is sent from there,
    // so it isn't exported or unpacked again; the result is the same as Copy and Paste.
    func sendSource(for entry: Entry) -> (entry: Entry, from: Location) {
        switch source {
        case .photos, .archive, .share, .sftp, .webdav:
            guard let ready = prepared[entry.id] else { break }
            let size = (try? ready.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            let file = Entry(id: ready.lastPathComponent, name: ready.lastPathComponent, isFolder: false, bytes: size, date: entry.date)
            return (file, .local(ready.deletingLastPathComponent()))
        default: break
        }
        return (entry, source)
    }

    func editableTarget(for entry: Entry) -> (url: URL, keep: AnyObject?)? {
        let isLocalNow = !entry.inCloud || downloadedIDs.contains(entry.id)
        guard !entry.isFolder, isLocalNow, PlainTextFile.canEdit(entry.name),
              (entry.bytes ?? 0) <= Int64(PlainTextFile.maxBytes) else { return nil }
        switch source {
        case let .folder(grant, folder):
            let url = folder.appendingPathComponent(entry.name)
            guard !Incoming.isInbox(url) else { return nil }
            return (url, grant)
        case let .place(place):
            guard entry.placeRole == .rootItem, let root = Places.shared.root(place) else { return nil }
            return (root.url.appendingPathComponent(entry.name), root)
        case let .selectedFiles(grants):
            guard let grant = grants.first(where: { $0.url.absoluteString == entry.id }),
                  !Incoming.isInbox(grant.url) else { return nil }
            return (grant.url, grant)
        default:
            return nil
        }
    }

    private static func mayEditRemotely(_ entry: Entry) -> Bool {
        !entry.isFolder && PlainTextFile.canEdit(entry.name) && (entry.bytes ?? 0) <= Int64(PlainTextFile.maxBytes)
    }

    func remoteEditTarget(for entry: Entry) -> (url: URL, remote: RemoteTextTarget)? {
        guard Self.mayEditRemotely(entry), let localURL = prepared[entry.id],
              let remote = remoteTargets[entry.id], source.allows == .all else { return nil }
        switch source {
        case .sftp, .webdav: return (localURL, remote)
        default: return nil
        }
    }

    func markEdited(_ entry: Entry) {
        if case .sftp = source {
            // Keep staged local copy updated so viewer reloads the newly saved contents immediately.
        } else if case .webdav = source {
            // Keep staged local copy updated so viewer reloads the newly saved contents immediately.
        } else {
            prepared.removeValue(forKey: entry.id)
        }
        outcome.modified = true
        revision = UUID()
    }

    private func workspace() throws -> URL {
        guard !closed else { throw CancellationError() }
        // Archive swipes can unpack concurrently. Each receipt describes exactly one unpack.
        if !source.isArchive, let first = workspaces.first { return first }
        let made = try source.copyWorkspace()
        Files.protectWorkspace(made)
        workspaces.append(made)
        return made
    }
    // Stops loading and removes the viewer's temporary files. With a transfer queue, the files are removed only
    // once the queue is empty, because a Send from the viewer copies the prepared file.
    func cleanup(deferringRemovalTo transfers: TransferCenter? = nil) {
        closed = true
        // Build 75 (NX075-06): every range still being read for the player is cancelled now.
        if let proxy = mediaProxy {
            mediaProxy = nil
            Task { await proxy.stop() }
        }
        for meter in activeMeters.values { meter.cancel() }
        activeMeters.removeAll()
        let pending = Array(inFlight.values)
        for task in pending { task.cancel() }
        inFlight.removeAll()
        prepared.removeAll()
        let folders = workspaces
        workspaces.removeAll()
        guard !folders.isEmpty else { return }
        let remove: @MainActor () -> Void = {
            Task.detached {
                for task in pending { _ = try? await task.value }
                for folder in folders {
                    Files.releaseWorkspace(folder)
                    CopyCleanup.shared.discard(folder)
                }
            }
        }
        if let transfers { transfers.whenIdle(remove) } else { remove() }
    }
}

struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}

// Full-screen viewer: swipe for the next or previous file, swipe in from the left edge (or pull the page down)
// to go back to the folder, tap a photo to hide or show the bars, Info, Edit, Share, and Send to the other pane.
struct ViewerView: View {
    @StateObject private var model: ViewerModel
    @ObservedObject private var other: Pane
    @ObservedObject private var transfers: TransferCenter
    @ObservedObject private var usbBridge = USBBridgeService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var sent = Set<String>()
    @State private var pendingSends = Set<String>()
    @State private var problem: String?
    @State private var showingInfo = false
    @State private var sharing: SharedFile?
    @State private var preparingShare = false
    @State private var editing: TextEditorRequest?
    @AppStorage(Motion.key) private var motion = Motion.standard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Bars hidden by a tap on a photo; the viewer follows the finger during a back swipe or pull-down.
    @State private var chromeHidden = false
    @State private var dragOffset = CGSize.zero
    // Set in init. With Xcode 27 a value given here as well would win over that one.
    @State private var shown: Bool
    @State private var leaving = false
    @State private var size = CGSize.zero
    // Where the file's thumbnail is, so the viewer opens out of it and shrinks back into it (iOS 18 zoom).
    private let zoom: Namespace.ID?

    init(request: ViewerRequest, other: Pane, transfers: TransferCenter, zoom: Namespace.ID? = nil) {
        _model = StateObject(wrappedValue: ViewerModel(request))
        _other = ObservedObject(wrappedValue: other)
        _transfers = ObservedObject(wrappedValue: transfers)
        self.zoom = zoom
        _shown = State(initialValue: zoom != nil)
    }

    private var entry: Entry { model.current }
    private var showsSend: Bool {
        other.message == nil && SendRule.allows(other.location, sourceFolder: model.sourceFolder(for: entry), origin: model.source)
    }

    var body: some View {
        NavigationStack {
            PagerView(count: model.items.count, index: $model.index, page: model.page, close: { leave() },
                      drag: { follow($0) }, toggleChrome: {
                          withAnimation(motion.quick(reduceMotion)) { chromeHidden.toggle() }
                      })
                .id(model.revision)
                .navigationTitle(entry.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { leaving = true; dismiss() }.accessibilityIdentifier("viewer-close")
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        if let target = model.editableTarget(for: entry) {
                            let current = entry
                            Button {
                                editing = TextEditorRequest(url: target.url, keep: target.keep) {
                                    model.markEdited(current)
                                }
                            } label: { Image(systemName: "square.and.pencil") }
                            .accessibilityLabel("Edit text").accessibilityIdentifier("viewer-edit")
                        } else if let remote = model.remoteEditTarget(for: entry) {
                            let current = entry
                            Button {
                                editing = TextEditorRequest(url: remote.url, displayName: current.name, remote: remote.remote, place: .of(model.source)) {
                                    model.markEdited(current)
                                }
                            } label: { Image(systemName: "square.and.pencil") }
                            .accessibilityLabel("Edit text").accessibilityIdentifier("viewer-edit")
                        }
                        Button { showingInfo = true } label: { Image(systemName: "info.circle") }
                            .accessibilityLabel("Info").accessibilityIdentifier("viewer-info")
                        Button(action: share) {
                            if preparingShare { ProgressView() } else { Image(systemName: "square.and.arrow.up") }
                        }.disabled(preparingShare).accessibilityLabel("Share").accessibilityIdentifier("viewer-share")
                    }
                }
                .toolbar(chromeHidden ? .hidden : .visible, for: .navigationBar)
                .safeAreaInset(edge: .bottom) {
                    // The question "Name already exists" belongs to this bar, so the bar stays while the question waits.
                    if !chromeHidden || transfers.asking { bottomBar.transition(motion.bar(reduceMotion)) }
                }
        }
        .background(Color(uiColor: .systemBackground))
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { size = geometry.size }
                    .onChange(of: geometry.size) { _, new in size = new }
            }
        }
        .offset(dragOffset)
        .opacity(shown ? 1 : 0)
        .scaleEffect(shown || reduceMotion ? 1 : 0.96)
        .statusBarHidden(chromeHidden)
        .persistentSystemOverlays(chromeHidden ? .hidden : .automatic)
        .presentationBackground(.clear)
        .onAppear { withAnimation(motion.spring(reduceMotion)) { shown = true } }
        .modifier(AsksInViewer(transfers: transfers, chromeHidden: $chromeHidden))
        .onChange(of: model.index) { _, _ in problem = nil }
        .sheet(isPresented: $showingInfo) { InfoView(entry: entry, model: model) }
        .sheet(item: $editing) { TextEditorSheet(request: $0) }
        .sheet(item: $sharing) { ActivityView(items: [$0.url]).presentationDetents([.medium, .large]) }
        .onDisappear { model.cleanup(deferringRemovalTo: transfers) }
        .modifier(ViewerZoom(sourceID: entry.id, namespace: zoom))
    }

    // The viewer moves with the finger; nil means the swipe was let go short of closing, so it springs back.
    private func follow(_ offset: CGSize?) {
        guard !leaving else { return }
        if let offset { dragOffset = offset }
        else { withAnimation(motion.spring(reduceMotion)) { dragOffset = .zero } }
    }
    // A back swipe or pull-down that went far enough: the viewer carries on off the screen, then closes. From here on its bar
    // doesn't ask "Name already exists" any more: the main screen does, once the viewer is gone.
    private func leave() {
        guard !leaving else { return }
        leaving = true
        if zoom != nil {
            // The zoom carries the page back into its thumbnail.
            withAnimation(motion.spring(reduceMotion)) { dragOffset = .zero }
            dismiss()
            return
        }
        let exit: CGSize
        if reduceMotion { exit = dragOffset }
        else if dragOffset.height > dragOffset.width { exit = CGSize(width: 0, height: max(size.height, 400)) }
        else { exit = CGSize(width: max(size.width, 400), height: 0) }
        withAnimation(motion.quick(reduceMotion)) {
            dragOffset = exit
            shown = false
        } completion: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { dismiss() }
        }
    }

    @ViewBuilder private var bottomBar: some View {
        if showsSend || problem != nil || transfers.running || usbBridge.pcTransfer != nil || !usbBridge.pcSaves.isEmpty {
            VStack(spacing: 6) {
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(Seaglass.red).multilineTextAlignment(.center)
                }
                if let snapshot = usbBridge.pcTransfer { USBPCTransferBar(snapshot: snapshot) }
                ForEach(usbBridge.pcSaves) { USBPCTransferBar(snapshot: $0.snapshot, save: $0) }
                if transfers.running {
                    TransferBar(center: transfers)
                }
                if showsSend {
                    let done = sent.contains(entry.id)
                    let pending = pendingSends.contains(entry.id)
                    Button(action: send) {
                        Label((done ? "Sent to " : pending ? "Queued/Sending to " : "Send to ") + other.location.addressText,
                              systemImage: done ? "checkmark.circle.fill" : "paperplane.fill")
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .contentTransition(.symbolEffect(.replace))
                            .onAccentWords()
                    }
                    .filledButton()
                    .controlSize(.large)
                    .disabled(done || pending || other.busy)
                    .accessibilityIdentifier("viewer-send")
                    .sensoryFeedback(.success, trigger: done)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            .conflictQuestion(transfers, inViewer: true, leaving: $leaving)
        }
    }

    private func send() {
        let current = entry
        guard !pendingSends.contains(current.id), !sent.contains(current.id) else { return }
        // A locked file of a 7z that was swiped to: its password is asked for in the list.
        if case let .archive(ref, _) = model.source {
            switch ref.access(for: [current]) {
            case .refresh: problem = NXProblem.hint(ArchiveRef.refreshMessage, doing: .copy, at: .archive, why: .changed); return
            case .password: problem = NXProblem.text(ArchivePasswordError.locked(current.name), doing: .copy, at: .archive); return
            case .ready: break
            }
        }
        // A photo or file the viewer already loaded is sent from that copy, so it isn't downloaded or exported
        // again. The viewer's temporary files stay until the transfer queue is empty (see cleanup).
        let source = model.sendSource(for: current)
        pendingSends.insert(current.id)
        let target = other
        problem = nil
        transfers.start([source.entry], from: source.from, to: target.location, move: false) { report in
            pendingSends.remove(current.id)
            if report.done > 0 { sent.insert(current.id) }
            if let words = report.message { problem = words }
            Task { await target.reload() }
        }
    }

    private func share() {
        let current = entry
        preparingShare = true
        problem = nil
        NXDiagnostics.asOne { Task {
            defer { preparingShare = false }
            do { sharing = SharedFile(url: try await model.file(for: current)) }
            catch { problem = NXProblem.text(error, doing: .share, at: .of(model.source)) }
        } }
    }
}

// Build 81: while a viewer is open, its own bar asks "Name already exists" (ConflictQuestion), so that bar has to be there.
private struct AsksInViewer: ViewModifier {
    @ObservedObject var transfers: TransferCenter
    @Binding var chromeHidden: Bool
    func body(content: Content) -> some View {
        content
            .onAppear { transfers.viewers += 1 }
            .onDisappear { transfers.viewers -= 1 }
            .onChange(of: transfers.asking) { _, asking in if asking { chromeHidden = false } }
    }
}

// Opens the viewer out of the file's thumbnail and closes it back into the thumbnail of the file shown.
struct ViewerZoom: ViewModifier {
    let sourceID: String
    let namespace: Namespace.ID?
    func body(content: Content) -> some View {
        if let namespace { content.navigationTransition(.zoom(sourceID: sourceID, in: namespace)) }
        else { content }
    }
}

// Pages are made only for the item shown and its neighbours.
struct PagerView: UIViewControllerRepresentable {
    let count: Int
    @Binding var index: Int
    let page: @MainActor (Int) -> PageController
    var close: () -> Void = {}
    // The viewer's offset while a back swipe or pull-down is under way; nil when it was let go short of closing.
    var drag: (CGSize?) -> Void = { _ in }
    // A single tap on a photo hides or shows the bars.
    var toggleChrome: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                         options: [.interPageSpacing: 16])
        pager.view.accentOnEveryButton()
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        pager.setViewControllers([context.coordinator.make(index, in: pager)], direction: .forward, animated: false)
        context.coordinator.addBackSwipe(to: pager)
        return pager
    }
    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
        var parent: PagerView
        init(_ parent: PagerView) { self.parent = parent }

        // A swipe in from the left edge goes back to the folder (closes the viewer), like the system back swipe.
        // Swipes that start anywhere else still move to the previous or next file.
        func addBackSwipe(to pager: UIPageViewController) {
            let swipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(backSwipe(_:)))
            swipe.edges = .left
            swipe.delegate = self
            pager.view.addGestureRecognizer(swipe)
        }
        // The viewer follows the finger, with a light tap when the swipe has gone far enough to close.
        private let feedback = ThresholdFeedback()
        @objc func backSwipe(_ swipe: UIScreenEdgePanGestureRecognizer) {
            guard let view = swipe.view else { return }
            let distance = swipe.translation(in: view).x
            switch swipe.state {
            case .began, .changed:
                parent.drag(CGSize(width: max(0, distance), height: 0))
                feedback.update(Self.closesOnBackSwipe(distance: distance, speed: 0, width: view.bounds.width))
            case .ended:
                feedback.reset()
                finishBackSwipe(distance: distance, speed: swipe.velocity(in: view).x, width: view.bounds.width)
            default:
                feedback.reset()
                parent.drag(nil)
            }
        }
        func finishBackSwipe(distance: CGFloat, speed: CGFloat, width: CGFloat) {
            if Self.closesOnBackSwipe(distance: distance, speed: speed, width: width) { parent.close() }
            else { parent.drag(nil) }
        }
        // Far enough (a third of the width, at most 120 points), or a quick flick that clearly moved inwards.
        nonisolated static func closesOnBackSwipe(distance: CGFloat, speed: CGFloat, width: CGFloat) -> Bool {
            guard distance > 0, width > 0 else { return false }
            return distance >= min(120, width / 3) || (speed >= 500 && distance >= 30)
        }
        // The page swipe, a zoomed photo or a 3D view under the finger waits until the edge swipe has failed,
        // which happens at once for a touch that doesn't start at the left edge. Gestures outside the viewer
        // (the system's own) never wait for it.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer is UIScreenEdgePanGestureRecognizer, let pagerView = gestureRecognizer.view,
                  let otherView = otherGestureRecognizer.view else { return false }
            return otherView.isDescendant(of: pagerView)
        }
        func make(_ index: Int, in pager: UIPageViewController) -> PageController {
            let page = parent.page(index)
            page.count = parent.count
            page.close = { [weak self] in self?.parent.close() }
            page.drag = { [weak self] offset in self?.parent.drag(offset) }
            page.toggleChrome = { [weak self] in self?.parent.toggleChrome() }
            page.step = { [weak self, weak pager] delta in
                guard let self, let pager else { return }
                self.go(delta, in: pager)
            }
            return page
        }
        // Moves to a neighbouring file without a swipe, for the 3D view's ‹ › buttons.
        // Taps during the slide are ignored, because a second slide on top of the first can crash the pager.
        private var moving = false
        func go(_ delta: Int, in pager: UIPageViewController) {
            guard !moving, let current = pager.viewControllers?.first as? PageController else { return }
            let target = current.index + delta
            guard target >= 0, target < parent.count else { return }
            moving = true
            pager.setViewControllers([make(target, in: pager)], direction: delta > 0 ? .forward : .reverse,
                                     animated: true) { [weak self] _ in
                self?.moving = false
            }
            parent.index = target
        }
        func pageViewController(_ pager: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? {
            guard let current = controller as? PageController, current.index > 0 else { return nil }
            return make(current.index - 1, in: pager)
        }
        func pageViewController(_ pager: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? {
            guard let current = controller as? PageController, current.index + 1 < parent.count else { return nil }
            return make(current.index + 1, in: pager)
        }
        func pageViewController(_ pager: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let current = pager.viewControllers?.first as? PageController else { return }
            parent.index = current.index
        }
    }
}

enum PageContent {
    case file(URL)
    case text(PlainTextDocument, Bool, String)
    case markdown(PlainTextDocument, String)
    case gcode(PlainTextDocument, GCodeModel, GCodeViewExtras)
    case image(UIImage)
    /// Build 75 (NX075-07): a remote picture shown thumbnail first, then screen size, then the original.
    case picture(ProgressivePicture)
    case video(AVPlayerItem)
    /// Build 75 (NX075-06): remote audio or video played through the local proxy, and how to download it
    /// when the format can't be played.
    case stream(URL, () async throws -> URL)
    /// Build 75 review (FIX-12): a remote file in a format the player can't open, with how to download it.
    case unplayable(() async throws -> URL)
    case drawing(DXFDrawing, URL?)
    case scad(SCADPagePayload)
    case model(Model3DContent, URL?)
    case failure(String)

    /// Build 85: the kind of page, for the line about a file that was opened. It stands for the kind of file, never for its name.
    var word: String {
        switch self {
        case .file: return "quick_look"
        case .text: return "text"
        case .markdown: return "markdown"
        case .gcode: return "gcode"
        case .image, .picture: return "picture"
        case .video, .stream: return "video"
        case .unplayable: return "not_playable"
        case .drawing: return "drawing"
        case .scad: return "openscad"
        case .model: return "model"
        case .failure: return "failure"
        }
    }
}

/// Build 75 review (FIX-12): why a streamed file stopped. Only a format the player can't decode is
/// "unsupported"; a changed file and a broken connection say so and can be opened again.
enum StreamProblem: Equatable {
    /// The file changed on the server while it played (the proxy's 409).
    case changed
    /// The connection or the server failed (5xx, a network error, or anything not known to be the format).
    case retry
    /// The player can't decode this format.
    case unsupported

    /// Containers and codecs AVPlayer doesn't play.
    static let unplayableExtensions: Set<String> = ["mkv", "dts", "avi", "wmv", "flv", "webm"]

    /// AVFoundation errors that mean the format itself can't be played.
    static let formatCodes: Set<Int> = [
        AVError.Code.fileFormatNotRecognized.rawValue, AVError.Code.failedToParse.rawValue,
        AVError.Code.decoderNotFound.rawValue, AVError.Code.decodeFailed.rawValue,
        AVError.Code.operationNotSupportedForAsset.rawValue, AVError.Code.formatUnsupported.rawValue,
    ]

    /// Reads the player item's last error-log status (an HTTP status, or a code with "HTTP 409" in its
    /// comment) and its error, including the errors it wraps.
    static func classify(status: Int?, comment: String?, error: Error?) -> StreamProblem {
        var http = status.flatMap { (100...599).contains($0) ? $0 : nil }
        if http == nil, let comment, let match = comment.range(of: #"HTTP (\d{3})"#, options: .regularExpression) {
            http = Int(comment[match].dropFirst(5))
        }
        if http == 409 { return .changed }
        if let http, http >= 500 { return .retry }
        var next = error.map { $0 as NSError }
        var depth = 0
        while let current = next, depth < 6 {
            if current.domain == NSURLErrorDomain || current.domain == NSPOSIXErrorDomain { return .retry }
            if current.domain == AVFoundationErrorDomain, formatCodes.contains(current.code) { return .unsupported }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return .retry
    }

    /// Build 75 review (FIX-10): where a streamed file opens again; nothing for a time that isn't a real one.
    static func resumePoint(_ at: CMTime?) -> CMTime? {
        guard let at, at.isValid, at.isNumeric, at > .zero else { return nil }
        return at
    }
}

/// Build 75 review (FIX-10): a streamed page lets go of its item when it is left, but not while its video
/// is full screen (that presentation also makes the page disappear).
struct StreamPageState: Equatable {
    private(set) var fullScreen = false
    private(set) var visible = false

    mutating func beginFullScreen() { fullScreen = true }
    mutating func endFullScreen() { fullScreen = false }
    mutating func appeared() { visible = true }

    /// The page disappeared: true when the player should pause and let go of its item.
    mutating func disappeared() -> Bool {
        guard !fullScreen else { return false }
        visible = false
        return true
    }

    /// Build 75 review (FIX-11): the item is made only for a page on screen, so a page loaded ahead of a
    /// swipe doesn't start reading.
    var attachesNow: Bool { visible || fullScreen }
}

final class PageController: UIViewController, UIGestureRecognizerDelegate, AVPlayerViewControllerDelegate {
    let index: Int
    // How many files the viewer has, and how to move to a neighbour; set by the pager.
    var count = 1
    var step: ((Int) -> Void)?
    var close: (() -> Void)?
    var drag: ((CGSize?) -> Void)?
    var toggleChrome: (() -> Void)?
    private let cancelWhenHidden: Bool
    private let load: () async -> PageContent
    private var task: Task<Void, Never>?
    private var player: AVPlayer?
    private var previewSource: QuickLookSource?
    // Build 75 (NX075-06): a streamed file, where it was when the page was left, and the unsupported state.
    private var streamURL: URL?
    private var streamSave: (() async throws -> URL)?
    private var streamWatch: NSKeyValueObservation?
    private var streamResume: CMTime?
    private var streamUnsupported = false
    private var streamState = StreamPageState()
    private var streamProblemView: UIView?
    private let spinner = UIActivityIndicatorView(style: .large)
    // Pull down to go back to the folder, for videos, documents and text as well as photos (build 44).
    private var pullDown: UIPanGestureRecognizer?
    private var pullKind = PullKind.none
    private let pullFeedback = ThresholdFeedback()

    enum PullKind: Equatable {
        case none
        // Nothing inside scrolls up and down (a video): a downward drag anywhere closes.
        case still
        // Text, Markdown and G-code scroll here: a downward drag closes only at the top.
        case scrolling
        // Quick Look shows documents in another process, so how far they are scrolled can't be read:
        // a downward drag closes when it starts near the top of the page.
        case document
    }

    init(index: Int, cancelWhenHidden: Bool, load: @escaping () async -> PageContent) {
        self.index = index
        self.cancelWhenHidden = cancelWhenHidden
        self.load = load
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        startLoading()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        streamState.appeared()
        if spinner.superview != nil && task == nil { startLoading() }
        // A streamed file let go of its connections when the page was left, or wasn't opened while the page
        // waited beside the one on screen; it opens now, where it was.
        attachStreamIfNeeded()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Build 75 review (FIX-10): full screen also makes the page disappear; the video keeps playing then.
        guard streamState.disappeared() else { return }
        // Build 75 (NX075-06): the player closes its connections, so the proxy cancels the reads for it.
        if streamURL != nil, let player {
            if player.currentItem != nil { streamResume = player.currentTime() }
            streamWatch = nil
            player.replaceCurrentItem(with: nil)
        }
        guard cancelWhenHidden else { return }
        task?.cancel()
        task = nil
    }

    /// Opens the streamed item for a page on screen that has none, where it was left.
    private func attachStreamIfNeeded() {
        guard let url = streamURL, !streamUnsupported, streamState.attachesNow,
              let player, player.currentItem == nil else { return }
        player.replaceCurrentItem(with: watched(AVPlayerItem(url: url)))
        // Build 75 review (FIX-10): only a real time is sought to.
        if let at = StreamProblem.resumePoint(streamResume) { player.seek(to: at) }
    }

    // Build 75 review (FIX-10): full screen keeps the item and keeps playing.
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        streamState.beginFullScreen()
    }
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            // A cancelled exit stays full screen.
            guard let self, !context.isCancelled else { return }
            self.streamState.endFullScreen()
        }
    }
    private func startLoading() {
        spinner.startAnimating()
        let load = self.load
        task = Task { [weak self] in
            let content = await load()
            guard let self, !Task.isCancelled else { return }
            self.spinner.removeFromSuperview()
            self.show(content)
        }
    }
    deinit { task?.cancel() }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Build 75 review (FIX-10): not when the video goes full screen.
        guard !streamState.fullScreen else { return }
        player?.pause()
    }

    private func show(_ content: PageContent) {
        switch content {
        case let .file(url):
            let source = QuickLookSource(url: url)
            previewSource = source
            let preview = QLPreviewController()
            preview.dataSource = source
            embed(preview)
            addPullDown(.document)
        case let .text(doc, mono, filename):
            embed(TextPreviewController(document: doc, monospaced: mono, filename: filename))
            addPullDown(.scrolling)
        case let .markdown(doc, html):
            embed(MarkdownPreviewController(document: doc, html: html))
            addPullDown(.scrolling)
        case let .gcode(doc, model, extras):
            embed(GCodePreviewController(document: doc, model: model, extras: extras))
            addPullDown(.scrolling)
        case let .image(image):
            let imageController = ZoomImageController(image: image)
            imageController.close = { [weak self] in self?.close?() }
            imageController.drag = { [weak self] offset in self?.drag?(offset) }
            imageController.toggleChrome = { [weak self] in self?.toggleChrome?() }
            embed(imageController)
        case let .picture(picture):
            let imageController = ZoomImageController(picture: picture)
            imageController.close = { [weak self] in self?.close?() }
            imageController.drag = { [weak self] offset in self?.drag?(offset) }
            imageController.toggleChrome = { [weak self] in self?.toggleChrome?() }
            embed(imageController)
        case let .drawing(drawing, folder):
            embed(DXFViewController(drawing: drawing, folder: folder))
        case let .scad(payload):
            embed(SCADViewController(payload: payload))
        case let .model(model, folder):
            embed(Model3DViewController(content: model, folder: folder))
        case let .video(item):
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let controller = AVPlayerViewController()
            let player = AVPlayer(playerItem: item)
            controller.player = player
            self.player = player
            embed(controller)
            addPullDown(.still)
        case let .stream(url, save):
            streamURL = url
            streamSave = save
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let controller = AVPlayerViewController()
            controller.delegate = self
            // Build 75 review (FIX-11): the item is made when the page is on screen (now, or in viewWillAppear),
            // so a page the pager loaded ahead doesn't start reading.
            let player = AVPlayer()
            controller.player = player
            self.player = player
            embed(controller)
            addPullDown(.still)
            attachStreamIfNeeded()
        case let .unplayable(save):
            streamSave = save
            showUnsupported()
        case let .failure(message):
            let label = UILabel()
            label.text = message.isEmpty ? "This item can’t be shown." : message
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = .secondaryLabel
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                         label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
                                         label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)])
        }
    }
    // A 3D view takes one-finger drags, so swiping between files is off while it shows.
    func lockPaging(_ locked: Bool) {
        guard let pager = parent as? UIPageViewController else { return }
        for case let scroll as UIScrollView in pager.view.subviews { scroll.isScrollEnabled = !locked }
    }

    private func addPullDown(_ kind: PullKind) {
        pullKind = kind
        guard pullDown == nil else { return }
        let pull = UIPanGestureRecognizer(target: self, action: #selector(pulled(_:)))
        pull.delegate = self
        view.addGestureRecognizer(pull)
        pullDown = pull
    }
    @objc private func pulled(_ pan: UIPanGestureRecognizer) {
        let distance = pan.translation(in: view).y
        switch pan.state {
        case .began, .changed:
            drag?(CGSize(width: 0, height: max(0, distance)))
            pullFeedback.update(ZoomImageController.closesOnPullDown(distance: distance, speed: 0, height: view.bounds.height))
        case .ended:
            pullFeedback.reset()
            if ZoomImageController.closesOnPullDown(distance: distance, speed: pan.velocity(in: view).y, height: view.bounds.height) { close?() }
            else { drag?(nil) }
        default:
            pullFeedback.reset()
            drag?(nil)
        }
    }
    // The scroll view under the finger that scrolls up and down, if there is one.
    private func verticalScroll(at point: CGPoint) -> UIScrollView? {
        var hit = view.hitTest(point, with: nil)
        while let current = hit, current !== view {
            if let scroll = current as? UIScrollView, scroll.isScrollEnabled,
               scroll.contentSize.height + scroll.adjustedContentInset.top + scroll.adjustedContentInset.bottom > scroll.bounds.height + 1 {
                return scroll
            }
            hit = current.superview
        }
        return nil
    }
    /// Whether a drag starts a pull-down: mostly downwards, and only from the top where the page scrolls.
    /// `scrollAtTop` is nil when it can't be read; then the drag has to start within `topBand` of the top.
    nonisolated static func beginsPull(kind: PullKind, velocity: CGPoint, scrollAtTop: Bool?, startY: CGFloat, topBand: CGFloat) -> Bool {
        guard kind != .none, velocity.y > 0, velocity.y > abs(velocity.x) * 1.5 else { return false }
        switch kind {
        case .none: return false
        case .still: return scrollAtTop ?? true
        case .scrolling: return scrollAtTop ?? true
        case .document: return scrollAtTop ?? (startY <= topBand)
        }
    }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pull = pullDown, gestureRecognizer === pull else { return true }
        let start = pull.location(in: view)
        let atTop = verticalScroll(at: start).map { $0.contentOffset.y <= -$0.adjustedContentInset.top + 1 }
        return Self.beginsPull(kind: pullKind, velocity: pull.velocity(in: view), scrollAtTop: atTop,
                               startY: start.y, topBand: view.safeAreaInsets.top + 140)
    }
    // Sliders and buttons (a video's scrubber) keep their drags.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === pullDown else { return true }
        return !(touch.view is UIControl)
    }
    // Scrolling and the page swipe wait until a pull-down has failed, which happens at once when it can't start.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pull = pullDown, gestureRecognizer === pull else { return false }
        return otherGestureRecognizer.view is UIScrollView
    }

    /// Watches a streamed item. Build 75 review (FIX-12): only a format the player can't play shows the
    /// unsupported message; a changed file or a broken connection says so and offers to open it again.
    private func watched(_ item: AVPlayerItem) -> AVPlayerItem {
        streamWatch = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let last = item.errorLog()?.events.last
            let problem = StreamProblem.classify(status: last?.errorStatusCode, comment: last?.errorComment, error: item.error)
            DispatchQueue.main.async {
                guard let self else { return }
                NXDiagnostics.shared.event("stream_failed", code: problem == .changed ? 409 : problem == .retry ? 502 : 415)
                switch problem {
                case .unsupported: self.showUnsupported()
                case .changed: self.showStreamProblem(RemoteMediaError.revisionChanged.errorDescription
                                                      ?? "The file changed on the server while it was playing. Open it again.")
                case .retry: self.showStreamProblem("The video stopped because the connection to the server was lost.")
                }
            }
        }
        return item
    }

    /// Build 75 review (FIX-12): a stream that stopped for a reason other than its format. Nothing is
    /// latched: Try Again opens the file afresh (a changed file is read at its new version).
    private func showStreamProblem(_ message: String) {
        guard !streamUnsupported, streamProblemView == nil else { return }
        if let player, player.currentItem != nil { streamResume = player.currentTime() }
        streamWatch = nil
        player?.replaceCurrentItem(with: nil)
        player = nil
        streamURL = nil
        clearChildren()
        let label = UILabel()
        label.text = message
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = .secondaryLabel
        var again = Seaglass.filled()
        again.title = "Try Again"
        let retry = UIButton(configuration: again, primaryAction: UIAction { [weak self] _ in self?.reloadStream() })
        retry.accessibilityIdentifier = "viewer-stream-try-again"
        var keep = UIButton.Configuration.bordered()
        keep.title = "Save to iPhone"
        let save = UIButton(configuration: keep, primaryAction: UIAction { [weak self] _ in self?.saveToPhone() })
        save.accessibilityIdentifier = "viewer-save-to-iphone"
        let stack = UIStackView(arrangedSubviews: [label, retry, save])
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                     stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
                                     stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)])
        streamProblemView = stack
    }

    /// Loads the page again, as when it first opened.
    private func reloadStream() {
        streamProblemView?.removeFromSuperview()
        streamProblemView = nil
        task?.cancel()
        task = nil
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        startLoading()
    }

    private func clearChildren() {
        for child in children {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
    }

    /// Build 75 (NX075-06): MKV, DTS and other formats AVPlayer can't play get a clear message and a way to
    /// keep the file on the iPhone, to open it in another app.
    private func showUnsupported() {
        guard !streamUnsupported else { return }
        streamUnsupported = true
        streamWatch = nil
        player?.replaceCurrentItem(with: nil)
        player = nil
        streamProblemView?.removeFromSuperview()
        streamProblemView = nil
        clearChildren()
        let label = UILabel()
        label.text = "This video or audio format can’t be played here. Save it to the iPhone to open it in another app."
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = .secondaryLabel
        var config = Seaglass.filled()
        config.title = "Save to iPhone"
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.saveToPhone() })
        button.accessibilityIdentifier = "viewer-save-to-iphone"
        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                     stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
                                     stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)])
    }

    /// Downloads the file as the viewer did before Build 75, then offers to save it in Files.
    private func saveToPhone() {
        guard let save = streamSave else { return }
        // Its own indicator: the page's loading spinner being shown again would reload the page.
        let saving = UIActivityIndicatorView(style: .medium)
        saving.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(saving)
        NSLayoutConstraint.activate([saving.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     saving.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -32)])
        saving.startAnimating()
        Task { [weak self] in
            let result: Result<URL, Error>
            do { result = .success(try await save()) } catch { result = .failure(error) }
            saving.stopAnimating()
            saving.removeFromSuperview()
            guard let self else { return }
            switch result {
            case let .success(url):
                self.present(UIDocumentPickerViewController(forExporting: [url], asCopy: true), animated: true)
            case let .failure(error):
                guard !(error is CancellationError) else { return }
                let alert = UIAlertController(title: "Couldn’t save", message: NXProblem.text(error, doing: .save, at: .iphone), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    private func embed(_ child: UIViewController) {
        addChild(child)
        child.view.frame = view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(child.view)
        child.didMove(toParent: self)
    }
}

final class QuickLookSource: NSObject, QLPreviewControllerDataSource {
    let url: URL
    init(url: URL) { self.url = url }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
}

// At fit size the outer page controller owns horizontal drags. Let UIKit handle
// pinches and taps as usual, and let the image take pans once zoomed in.
private final class PhotoScrollView: UIScrollView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, zoomScale <= minimumZoomScale { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

// A photo that fits the screen, zooms with two fingers and double-tap, and pages when not zoomed.
// A single tap hides or shows the viewer's bars; pulling the photo down (when not zoomed) goes back to the folder.
final class ZoomImageController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let scroll = PhotoScrollView()
    private let imageView: UIImageView
    private var laidOutSize = CGSize.zero
    private let feedback = ThresholdFeedback()
    private var pullDown: UIPanGestureRecognizer?
    var close: (() -> Void)?
    var drag: ((CGSize?) -> Void)?
    var toggleChrome: (() -> Void)?
    // Build 75 (NX075-07): a remote picture loads in steps; nil for a photo that is already whole.
    private let loader: ProgressiveImageLoader?
    private let loading = UIActivityIndicatorView(style: .large)
    private var originalButton: UIButton?
    private var failureLabel: UILabel?

    init(image: UIImage) {
        imageView = UIImageView(image: image)
        loader = nil
        super.init(nibName: nil, bundle: nil)
    }
    init(picture: ProgressivePicture) {
        imageView = UIImageView(image: nil)
        loader = ProgressiveImageLoader(picture)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.delegate = self
        scroll.accessibilityIdentifier = "viewer-photo"
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .fast
        imageView.contentMode = .scaleAspectFit
        scroll.addSubview(imageView)
        view.addSubview(scroll)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)
        let pull = UIPanGestureRecognizer(target: self, action: #selector(pulled(_:)))
        pull.delegate = self
        scroll.addGestureRecognizer(pull)
        pullDown = pull
        if loader != nil { addProgressiveControls() }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loader?.appear(previewPixels: BoundedImage.previewSide(screen: view.bounds.size, scale: traitCollection.displayScale))
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Swiped away or closed: the screen-size and original reads stop at once.
        loader?.disappear()
    }
    private func addProgressiveControls() {
        loading.hidesWhenStopped = true
        loading.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loading)
        var config = UIButton.Configuration.gray()
        config.title = "Original"
        config.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right")
        config.imagePadding = 6
        config.cornerStyle = .capsule
        config.buttonSize = .small
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.loader?.loadOriginal() })
        button.accessibilityIdentifier = "viewer-load-original"
        button.accessibilityLabel = "Load original"
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isHidden = true
        view.addSubview(button)
        originalButton = button
        NSLayoutConstraint.activate([
            loading.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loading.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            button.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            button.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
        ])
        loader?.onImage = { [weak self] image, _ in self?.showStep(image) }
        loader?.onBusy = { [weak self] _, _ in self?.updateProgressiveControls() }
        loader?.onFailure = { [weak self] message, nothingShown in self?.showProblem(message, nothingShown: nothingShown) }
    }
    /// A sharper step replaces the picture without moving it, when it has the same shape.
    private func showStep(_ image: UIImage) {
        let previous = imageView.image?.size
        imageView.image = image
        failureLabel?.removeFromSuperview()
        failureLabel = nil
        if let previous, Self.sameShape(previous, image.size), imageView.bounds.width > 0 {
            scroll.maximumZoomScale = max(4, image.size.width / imageView.bounds.width, scroll.zoomScale)
        } else {
            fit()
        }
        updateProgressiveControls()
    }
    private func updateProgressiveControls() {
        guard let loader, let button = originalButton else { return }
        let hasPicture = imageView.image != nil
        if (loader.isLoadingPreview || loader.isLoadingOriginal) && loader.tier < .preview && failureLabel == nil {
            loading.style = hasPicture ? .medium : .large
            loading.startAnimating()
        } else {
            loading.stopAnimating()
        }
        button.isHidden = !(loader.tier == .placeholder || loader.tier == .preview) || failureLabel != nil
        button.isEnabled = !loader.isLoadingOriginal
        button.configuration?.showsActivityIndicator = loader.isLoadingOriginal
    }
    private func showProblem(_ message: String, nothingShown: Bool) {
        guard nothingShown else {
            let alert = UIAlertController(title: "Couldn’t load the original", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert, animated: true)
            return
        }
        failureLabel?.removeFromSuperview()
        imageView.image = nil
        let label = UILabel()
        label.text = message.isEmpty ? "This item can’t be shown." : message
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = .secondaryLabel
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                     label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
                                     label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)])
        failureLabel = label
        updateProgressiveControls()
    }
    nonisolated static func sameShape(_ a: CGSize, _ b: CGSize) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
        return abs(a.width / a.height - b.width / b.height) < 0.01
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard scroll.bounds.size != laidOutSize else { return }
        laidOutSize = scroll.bounds.size
        fit()
    }
    private func fit() {
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0,
              laidOutSize.width > 0, laidOutSize.height > 0 else { return }
        scroll.zoomScale = 1
        let scale = min(laidOutSize.width / image.size.width, laidOutSize.height / image.size.height)
        let fitted = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        imageView.frame = CGRect(origin: .zero, size: fitted)
        scroll.contentSize = fitted
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = max(4, 1 / scale)
        center()
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        center()
        // Build 75 (NX075-07): zooming in past 1.5× brings the original.
        if let loader, ProgressiveImageLoader.wantsOriginal(zoomScale: scroll.zoomScale) { loader.loadOriginal() }
    }
    private func center() {
        let bounds = scroll.bounds.size
        let content = scroll.contentSize
        let x = max(0, (bounds.width - content.width) / 2)
        let y = max(0, (bounds.height - content.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }
    // Converting the tap into image coordinates includes the scroll view's zoom, pan and centering.
    nonisolated static func outsidePhoto(_ point: CGPoint, bounds: CGRect) -> Bool {
        !bounds.isEmpty && !bounds.contains(point)
    }
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        if imageView.image != nil, Self.outsidePhoto(gesture.location(in: imageView), bounds: imageView.bounds) {
            close?()
        } else { toggleChrome?() }
    }
    @objc private func pulled(_ pan: UIPanGestureRecognizer) {
        let distance = pan.translation(in: view).y
        switch pan.state {
        case .began, .changed:
            drag?(CGSize(width: 0, height: max(0, distance)))
            feedback.update(Self.closesOnPullDown(distance: distance, speed: 0, height: view.bounds.height))
        case .ended:
            feedback.reset()
            if Self.closesOnPullDown(distance: distance, speed: pan.velocity(in: view).y, height: view.bounds.height) { close?() }
            else { drag?(nil) }
        default:
            feedback.reset()
            drag?(nil)
        }
    }
    // Starts only for a mostly downward drag on a photo that isn't zoomed in.
    nonisolated static func beginsPullDown(velocity: CGPoint, zoomedIn: Bool) -> Bool {
        !zoomedIn && velocity.y > 0 && velocity.y > abs(velocity.x) * 1.5
    }
    // Far enough (a quarter of the height, at most 140 points), or a quick flick downwards.
    nonisolated static func closesOnPullDown(distance: CGFloat, speed: CGFloat, height: CGFloat) -> Bool {
        guard distance > 0, height > 0 else { return false }
        return distance >= min(140, height / 4) || (speed >= 800 && distance >= 40)
    }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pull = pullDown, gestureRecognizer === pull else { return true }
        return Self.beginsPullDown(velocity: pull.velocity(in: view), zoomedIn: scroll.zoomScale > scroll.minimumZoomScale + 0.01)
    }
    // The page swipe waits until a pull-down has failed, which happens at once for a sideways swipe.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pull = pullDown, gestureRecognizer === pull, let other = otherGestureRecognizer.view else { return false }
        return other is UIScrollView && other !== scroll
    }
    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        if scroll.zoomScale > 1 {
            scroll.setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
        }
    }
}

// A light tap when a swipe crosses the point where letting go closes the viewer.
@MainActor final class ThresholdFeedback {
    private let generator = UIImpactFeedbackGenerator(style: .light)
    private var past = false
    func update(_ isPast: Bool) {
        if isPast && !past { generator.impactOccurred() }
        past = isPast
    }
    func reset() { past = false }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

import UIKit
import ImageIO

/// Build 75 (NX075-07): a picture on a PC or server shown in three steps, so a 48 MP photo never has to
/// arrive or be decoded whole just to be looked at:
/// 1. the thumbnail the list or grid already made, at once;
/// 2. a screen-size picture (at most 2048 pixels on its longer side), made on the PC by NewExplorer
///    Companion or decoded here from the file at screen size;
/// 3. the original, only on zoom past 1.5×, or the Original button. Share, Save and Send always use the
///    original file, so its bytes stay exactly as they are.
/// Swiping away or closing cancels steps 2 and 3 at once.
struct ProgressivePicture {
    let placeholder: UIImage?
    let preview: @MainActor (_ maxPixels: Int) async throws -> UIImage
    let original: @MainActor () async throws -> UIImage
    /// Build 75 review (MED-10): the screen-size step reads the whole file (a share, an SFTP server, a plain
    /// WebDAV server), so a failed step isn't followed at once by the original, which would read it again.
    var previewReadsWholeFile = false
    /// Build 85: where the picture is, for the line about opening it.
    var place: NXPlace?
}

/// Decodes pictures at a bounded size, off the main thread, so the full-size bitmap is never made.
enum BoundedImage {
    /// The screen-size step is never larger than this.
    static let previewPixels = 2048
    /// The original is decoded at most this large on its longer side, so a 48 MP photo (8064 pixels) shows
    /// at full resolution and a larger panorama can't use more than about 200 MiB of memory.
    static let originalPixels = 8192

    /// The longer side, in pixels, of the screen-size step for a screen this big.
    static func previewSide(screen: CGSize, scale: CGFloat) -> Int {
        guard screen.width > 0, screen.height > 0 else { return previewPixels }
        let longer = max(screen.width, screen.height) * max(scale, 1)
        return min(previewPixels, max(256, Int(longer.rounded(.up))))
    }

    static func image(data: Data, maxPixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return image(source, maxPixels: maxPixels)
    }

    static func image(url: URL, maxPixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return image(source, maxPixels: maxPixels)
    }

    // A local page should not put Quick Look's own pager inside our pager. Only take
    // stills we can decode at full resolution, preserving animated and multi-image files.
    static func localStill(_ url: URL) -> (preview: UIImage, needsOriginal: Bool)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source),
              (type as String) == "public.png" || (type as String) == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, max(width, height) <= originalPixels,
              let preview = image(source, maxPixels: previewPixels) else { return nil }
        return (preview, max(width, height) > previewPixels)
    }

    private static func image(_ source: CGImageSource, maxPixels: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixels),
        ]
        guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: picture)
    }

    /// The same, off the main thread; a picture that can't be read is an error.
    static func decode(data: Data, maxPixels: Int) async throws -> UIImage {
        let made = await Task.detached(priority: .userInitiated) { image(data: data, maxPixels: maxPixels) }.value
        try Task.checkCancellation()
        guard let made else { throw ExplorerError("This picture can’t be shown.", why: .damaged) }
        return made
    }

    static func decode(url: URL, maxPixels: Int) async throws -> UIImage {
        let made = await Task.detached(priority: .userInitiated) { image(url: url, maxPixels: maxPixels) }.value
        try Task.checkCancellation()
        guard let made else { throw ExplorerError("This picture can’t be shown.", why: .damaged) }
        return made
    }
}

/// Runs the three steps of a `ProgressivePicture` for one viewer page.
@MainActor
final class ProgressiveImageLoader {
    enum Tier: Int, Comparable {
        case none, placeholder, preview, original
        static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private let picture: ProgressivePicture
    private(set) var tier = Tier.none
    private var previewImage: UIImage?
    private var previewTask: Task<Void, Never>?
    private var originalTask: Task<Void, Never>?
    /// A new image to show, and which step it is.
    var onImage: ((UIImage, Tier) -> Void)?
    /// Whether a step is loading.
    var onBusy: ((_ preview: Bool, _ original: Bool) -> Void)?
    /// A step failed; `nothingShown` when the page has no picture worth looking at.
    var onFailure: ((_ message: String, _ nothingShown: Bool) -> Void)?

    init(_ picture: ProgressivePicture) {
        self.picture = picture
    }

    /// Build 75 review (MED-10): a loader let go of with the page stops its reads.
    deinit {
        previewTask?.cancel()
        originalTask?.cancel()
    }

    private var began: TimeInterval?
    /// Build 85: the first picture worth looking at is what a person waits for.
    private func shown() {
        guard let began else { return }
        self.began = nil
        NXStep.ended(.openFile, at: picture.place, kind: "picture", began: began)
    }

    var isLoadingPreview: Bool { previewTask != nil }
    var isLoadingOriginal: Bool { originalTask != nil }

    /// Zooming past this asks for the original.
    nonisolated static func wantsOriginal(zoomScale: CGFloat) -> Bool { zoomScale > 1.5 }

    /// The page is on screen: show the thumbnail, then load the screen-size step.
    func appear(previewPixels: Int) {
        if tier == .none, let placeholder = picture.placeholder {
            tier = .placeholder
            onImage?(placeholder, .placeholder)
        }
        guard tier < .preview, previewTask == nil, originalTask == nil else { return }
        began = ProcessInfo.processInfo.systemUptime
        let side = min(BoundedImage.previewPixels, max(256, previewPixels))
        let load = picture.preview
        previewTask = Task { [weak self] in
            do {
                let image = try await load(side)
                guard let self, !Task.isCancelled else { return }
                self.previewTask = nil
                if self.tier < .preview {
                    self.previewImage = image
                    self.tier = .preview
                    self.onImage?(image, .preview)
                    self.shown()
                }
                self.reportBusy()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.previewTask = nil
                // No screen-size step (an older PC, or the PC couldn't draw it): the original instead.
                if error is CancellationError { self.reportBusy(); return }
                // Build 75 review (MED-10): the step already read the whole file; the Original button can
                // still try again.
                if self.picture.previewReadsWholeFile {
                    self.reportBusy()
                    self.onFailure?(NXProblem.text(error, doing: .viewer, at: self.picture.place), self.tier < .preview)
                    return
                }
                self.startOriginal()
            }
        }
        reportBusy()
    }

    /// The page was swiped away or the viewer closed: every read stops now, and the original's memory is
    /// let go of (the screen-size step stays, for a swipe back).
    func disappear() {
        previewTask?.cancel()
        previewTask = nil
        originalTask?.cancel()
        originalTask = nil
        if tier == .original, let previewImage {
            tier = .preview
            onImage?(previewImage, .preview)
        }
        reportBusy()
    }

    /// The Original button, or a zoom past 1.5×.
    func loadOriginal() {
        startOriginal()
    }

    private func startOriginal() {
        guard tier < .original, originalTask == nil else { return }
        let load = picture.original
        originalTask = Task { [weak self] in
            do {
                let image = try await load()
                guard let self, !Task.isCancelled else { return }
                self.originalTask = nil
                self.previewTask?.cancel()
                self.previewTask = nil
                self.tier = .original
                self.onImage?(image, .original)
                self.shown()
                self.reportBusy()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.originalTask = nil
                self.reportBusy()
                guard !(error is CancellationError) else { return }
                self.onFailure?(NXProblem.text(error, doing: .viewer, at: self.picture.place), self.tier < .preview)
            }
        }
        reportBusy()
    }

    private func reportBusy() {
        onBusy?(previewTask != nil, originalTask != nil)
    }
}

import UIKit
import XCTest
@testable import Newexplorer

/// Build 75 (NX075-07): remote pictures show the thumbnail, then a screen-size picture, then the original only
/// when asked; swiping away cancels what is still loading.
@MainActor
final class ProgressiveImageTests: XCTestCase {
    private final class Probe {
        var previewStarted = 0
        var previewCancelled = 0
        var originalStarted = 0
        var originalCancelled = 0
        var previewSides: [Int] = []
    }

    private static func picture(width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// Waits until a read is cancelled; a read that isn't cancelled would wait a minute.
    private static func hang() async throws {
        try await Task.sleep(nanoseconds: 60_000_000_000)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out", file: file, line: line)
    }

    func testSwipingAwayCancelsTheScreenSizeRead() async {
        let probe = Probe()
        let loader = ProgressiveImageLoader(ProgressivePicture(
            placeholder: Self.picture(width: 96, height: 72),
            preview: { side in
                probe.previewStarted += 1
                probe.previewSides.append(side)
                do { try await Self.hang() } catch { probe.previewCancelled += 1; throw error }
                return Self.picture(width: 10, height: 10)
            },
            original: {
                probe.originalStarted += 1
                return Self.picture(width: 10, height: 10)
            }))
        var shown: [ProgressiveImageLoader.Tier] = []
        loader.onImage = { _, tier in shown.append(tier) }
        loader.appear(previewPixels: 9000)
        XCTAssertEqual(shown, [.placeholder], "the grid's thumbnail shows at once")
        await waitUntil { probe.previewStarted == 1 }
        XCTAssertEqual(probe.previewSides, [2048], "the screen-size step is never over 2048 pixels")
        XCTAssertTrue(loader.isLoadingPreview)

        loader.disappear()
        await waitUntil { probe.previewCancelled == 1 }
        XCTAssertFalse(loader.isLoadingPreview)
        XCTAssertEqual(probe.originalStarted, 0, "a cancelled step doesn't fall back to the original")
        XCTAssertEqual(loader.tier, .placeholder)
    }

    func testSwipingAwayCancelsTheOriginalAndLetsItsMemoryGo() async {
        let probe = Probe()
        let loader = ProgressiveImageLoader(ProgressivePicture(
            placeholder: nil,
            preview: { _ in Self.picture(width: 40, height: 30) },
            original: {
                probe.originalStarted += 1
                if probe.originalStarted == 1 {
                    do { try await Self.hang() } catch { probe.originalCancelled += 1; throw error }
                }
                return Self.picture(width: 400, height: 300)
            }))
        loader.appear(previewPixels: 1334)
        await waitUntil { loader.tier == .preview }
        loader.loadOriginal()
        await waitUntil { probe.originalStarted == 1 }
        XCTAssertTrue(loader.isLoadingOriginal)
        loader.disappear()
        await waitUntil { probe.originalCancelled == 1 }
        XCTAssertFalse(loader.isLoadingOriginal)
        XCTAssertEqual(loader.tier, .preview)

        // Back on the page, the original loads when asked, then is let go of when the page is left.
        loader.appear(previewPixels: 1334)
        loader.loadOriginal()
        await waitUntil { loader.tier == .original }
        var shown: [ProgressiveImageLoader.Tier] = []
        loader.onImage = { _, tier in shown.append(tier) }
        loader.disappear()
        XCTAssertEqual(loader.tier, .preview)
        XCTAssertEqual(shown, [.preview])
    }

    func testTheOriginalLoadsOnlyOnZoomOrTheButton() async {
        let probe = Probe()
        let loader = ProgressiveImageLoader(ProgressivePicture(
            placeholder: nil,
            preview: { _ in Self.picture(width: 40, height: 30) },
            original: {
                probe.originalStarted += 1
                return Self.picture(width: 400, height: 300)
            }))
        loader.appear(previewPixels: 2048)
        await waitUntil { loader.tier == .preview }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(probe.originalStarted, 0, "browsing never reads the original")

        XCTAssertFalse(ProgressiveImageLoader.wantsOriginal(zoomScale: 1))
        XCTAssertFalse(ProgressiveImageLoader.wantsOriginal(zoomScale: 1.5))
        XCTAssertTrue(ProgressiveImageLoader.wantsOriginal(zoomScale: 1.51))

        loader.loadOriginal()
        loader.loadOriginal()
        await waitUntil { loader.tier == .original }
        loader.loadOriginal()
        XCTAssertEqual(probe.originalStarted, 1, "asked once, read once")
    }

    func testNoScreenSizeStepFallsBackToTheOriginal() async {
        let probe = Probe()
        var failures: [String] = []
        let loader = ProgressiveImageLoader(ProgressivePicture(
            placeholder: nil,
            preview: { _ in throw ExplorerError("No preview") },
            original: {
                probe.originalStarted += 1
                return Self.picture(width: 400, height: 300)
            }))
        loader.onFailure = { message, _ in failures.append(message) }
        loader.appear(previewPixels: 2048)
        await waitUntil { loader.tier == .original }
        XCTAssertEqual(probe.originalStarted, 1)
        XCTAssertTrue(failures.isEmpty)
    }

    /// Build 75 review (MED-10): on a share, an SFTP server or a plain WebDAV server the screen-size step
    /// already read the whole file, so its failure doesn't read the file a second time for the original.
    func testAFailedStepThatReadTheWholeFileIsNotReadAgain() async {
        let probe = Probe()
        var failures: [String] = []
        var nothingShown: [Bool] = []
        let loader = ProgressiveImageLoader(ProgressivePicture(
            placeholder: nil,
            preview: { _ in throw ExplorerError("The connection was lost.") },
            original: {
                probe.originalStarted += 1
                return Self.picture(width: 400, height: 300)
            },
            previewReadsWholeFile: true))
        loader.onFailure = { message, empty in
            failures.append(message)
            nothingShown.append(empty)
        }
        loader.appear(previewPixels: 2048)
        await waitUntil { !failures.isEmpty }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(probe.originalStarted, 0, "the file is not read a second time")
        XCTAssertEqual(failures, ["The connection was lost."])
        XCTAssertEqual(nothingShown, [true])
        // The Original button still tries again.
        loader.loadOriginal()
        await waitUntil { loader.tier == .original }
        XCTAssertEqual(probe.originalStarted, 1)
    }

    func testBoundedDecodeStaysWithinItsCap() throws {
        let big = Self.picture(width: 3000, height: 2000)
        let data = try XCTUnwrap(big.pngData())
        let small = try XCTUnwrap(BoundedImage.image(data: data, maxPixels: 2048))
        XCTAssertEqual(max(small.size.width, small.size.height), 2048)
        XCTAssertEqual(small.size.width / small.size.height, 1.5, accuracy: 0.01)
        // A picture smaller than the cap isn't enlarged.
        let tiny = try XCTUnwrap(BoundedImage.image(data: XCTUnwrap(Self.picture(width: 300, height: 200).pngData()), maxPixels: 2048))
        XCTAssertLessThanOrEqual(max(tiny.size.width, tiny.size.height), 300)

        XCTAssertEqual(BoundedImage.previewSide(screen: CGSize(width: 440, height: 956), scale: 3), 2048)
        XCTAssertEqual(BoundedImage.previewSide(screen: CGSize(width: 375, height: 667), scale: 2), 1334)
        XCTAssertEqual(BoundedImage.previewSide(screen: .zero, scale: 3), 2048)
        XCTAssertEqual(BoundedImage.originalPixels, 8192)
    }

    func testSharperStepsKeepTheZoomWhenTheShapeIsTheSame() {
        XCTAssertTrue(ZoomImageController.sameShape(CGSize(width: 2048, height: 1536), CGSize(width: 8064, height: 6048)))
        XCTAssertFalse(ZoomImageController.sameShape(CGSize(width: 2048, height: 1536), CGSize(width: 6048, height: 8064)))
        XCTAssertFalse(ZoomImageController.sameShape(.zero, CGSize(width: 10, height: 10)))
    }

    func testLocalPNGWithNeighboursUsesThePhotoPager() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = ["first.png", "second.png"]
        for name in names {
            let data = try XCTUnwrap(Self.picture(width: 96, height: 64).pngData())
            try data.write(to: folder.appendingPathComponent(name))
        }
        let rows = try Directory.localEntries(folder)
        XCTAssertEqual(rows.count, 2)
        let model = ViewerModel(ViewerRequest(items: rows, start: 0, source: .local(folder), outcome: ViewerOutcome()))
        defer { model.cleanup() }
        for index in rows.indices {
            let page = model.page(index)
            page.loadViewIfNeeded()
            await waitUntil { !page.children.isEmpty }
            let photo = try XCTUnwrap(page.children.first as? ZoomImageController)
            let scroll = try XCTUnwrap(photo.view.subviews.compactMap { $0 as? UIScrollView }.first)
            XCTAssertEqual(scroll.accessibilityIdentifier, "viewer-photo")
            XCTAssertFalse(scroll.gestureRecognizerShouldBegin(scroll.panGestureRecognizer))
        }
    }

    func testLocalStillUsesBoundedPreviewAndRejectsInvalidImages() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try XCTUnwrap(Self.picture(width: BoundedImage.previewPixels + 64, height: 128).pngData())
        try data.write(to: url)
        let picture = try XCTUnwrap(BoundedImage.localStill(url))
        XCTAssertTrue(picture.needsOriginal)
        XCTAssertLessThanOrEqual(picture.preview.size.width, CGFloat(BoundedImage.previewPixels))
        try Data("invalid".utf8).write(to: url)
        XCTAssertNil(BoundedImage.localStill(url))
    }

    func testThumbnailVersionsAreTheGridsKeys() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let row = Entry(id: "IMG_1.HEIC", name: "IMG_1.HEIC", isFolder: false, bytes: 1234, date: date)
        let stamp = "|" + String(date.timeIntervalSince1970) + "|1234"
        XCTAssertEqual(Thumbnail.stamp(row), stamp)
        XCTAssertEqual(Thumbnail.fetchedVersion(place: "PC/Photos", row: row),
                       "fetched|PC/Photos|IMG_1.HEIC|IMG_1.HEIC" + stamp)
        XCTAssertEqual(Set(ViewerModel.progressiveExtensions).isSuperset(of: ["jpg", "heic", "png", "dng"]), true)
        XCTAssertFalse(ViewerModel.progressiveExtensions.contains("gif"), "Quick Look animates GIFs")
    }
}

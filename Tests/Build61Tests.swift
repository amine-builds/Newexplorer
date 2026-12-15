import XCTest
import UIKit
@testable import Newexplorer

/// Build 61: grid size, text in pictures and PNG thumbnails.
@MainActor
final class Build61Tests: XCTestCase {
    private func tempFolder(_ tag: String) -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("build61-\(tag)-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func pngData(side: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }.pngData()!
    }

    func testGridSizeIsRememberedPerPaneAndKeptInRange() {
        let suite = "build61-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let layouts = PaneLayouts(defaults: defaults)
        XCTAssertEqual(layouts.columns("Left"), 3, "3 per row stays the default")
        layouts.setColumns(5, for: "Left")
        layouts.setColumns(9, for: "Right")
        XCTAssertEqual(layouts.columns("Left"), 5)
        XCTAssertEqual(layouts.columns("Right"), 6, "at most 6 per row")
        layouts.setColumns(1, for: "Right")
        XCTAssertEqual(layouts.columns("Right"), 2, "at least 2 per row")
        XCTAssertEqual(PaneLayouts(defaults: defaults).columns("Left"), 5, "the choice survives a restart")
    }

    func testTileSizeFollowsTilesPerRow() {
        XCTAssertEqual(Thumbnail.gridTile(columns: 3), Thumbnail.gridSide)
        XCTAssertGreaterThan(Thumbnail.gridTile(columns: 2), Thumbnail.gridTile(columns: 3))
        XCTAssertLessThan(Thumbnail.gridTile(columns: 6), Thumbnail.gridTile(columns: 4))
    }

    func testPictureTextIsReadOnceAndCached() throws {
        let folder = tempFolder("ocr")
        let picture = folder.appendingPathComponent("IMG_0001.PNG")
        try pngData(side: 40).write(to: picture)
        var reads = 0
        let cacheFile = folder.appendingPathComponent("cache.json")
        let text = PictureText(file: cacheFile) { _ in reads += 1; return "Invoice\nNo. 2026" }
        let size = try XCTUnwrap(picture.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertTrue(text.contains(picture, size: size, date: nil, query: "invoice no."))
        XCTAssertFalse(text.contains(picture, size: size, date: nil, query: "receipt"))
        XCTAssertEqual(reads, 1)
        text.save()
        let reopened = PictureText(file: cacheFile) { _ in XCTFail("the saved text is used"); return nil }
        XCTAssertTrue(reopened.contains(picture, size: size, date: nil, query: "2026"))
        XCTAssertTrue(PictureText.isPicture(picture))
        XCTAssertFalse(PictureText.isPicture(folder.appendingPathComponent("notes.txt")))
    }

    func testSearchInsideFilesFindsTextInPictures() throws {
        let folder = tempFolder("scan")
        let sub = folder.appendingPathComponent("Scans", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try pngData(side: 40).write(to: sub.appendingPathComponent("IMG_0002.png"))
        let text = PictureText(file: nil) { _ in "Boarding pass TUN" }
        let plain = try DeepSearch.scan("boarding", below: folder, hidden: false, contentSearch: false, pictures: text)
        XCTAssertTrue(plain.isEmpty, "without Search inside files only names count")
        let found = try DeepSearch.scan("boarding", below: folder, hidden: false, contentSearch: true, pictures: text)
        XCTAssertEqual(found.map { $0.0.name }, ["IMG_0002.png"])
        XCTAssertEqual(found.first?.0.note, "Scans · Text in picture")
    }

    func testPictureThumbnailIsDrawnFromTheFile() throws {
        let folder = tempFolder("png")
        let picture = folder.appendingPathComponent("chart.png")
        try pngData(side: 600).write(to: picture)
        let made = try XCTUnwrap(ImageFileThumbnail.image(picture, maxPixels: 120))
        XCTAssertLessThanOrEqual(max(made.size.width * made.scale, made.size.height * made.scale), 120)
        XCTAssertTrue(ImageFileThumbnail.isPicture("chart.PNG"))
        XCTAssertFalse(ImageFileThumbnail.isPicture("notes.txt"))
    }
}

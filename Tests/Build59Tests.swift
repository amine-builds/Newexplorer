import XCTest
import UIKit
@testable import Newexplorer

/// Build 59: edge-to-edge glass layout and the background picker.
@MainActor
final class Build59Tests: XCTestCase {
    private func makeStore() -> (AppBackground, UserDefaults, URL) {
        let suite = "build59-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        return (AppBackground(defaults: defaults, folder: folder), defaults, folder)
    }

    private func photoData(width: CGFloat, height: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return image.jpegData(compressionQuality: 0.8)!
    }

    func testPanesTouchWithNoGap() {
        XCTAssertEqual(ExplorerView.paneGap, 0)
        let tall = CGSize(width: 400, height: 800)
        XCTAssertEqual(ExplorerView.paneFrame(index: 0, active: 0, tabMode: false, size: tall, gap: ExplorerView.paneGap),
                       CGRect(x: 0, y: 0, width: 400, height: 400))
        XCTAssertEqual(ExplorerView.paneFrame(index: 1, active: 0, tabMode: false, size: tall, gap: ExplorerView.paneGap),
                       CGRect(x: 0, y: 400, width: 400, height: 400))
        let wide = CGSize(width: 1000, height: 700)
        XCTAssertEqual(ExplorerView.paneFrame(index: 1, active: 0, tabMode: false, size: wide, gap: ExplorerView.paneGap),
                       CGRect(x: 500, y: 0, width: 500, height: 700))
    }

    func testSampleIsTheFirstBackgroundAndTheChoiceIsKept() {
        let (store, defaults, folder) = makeStore()
        XCTAssertEqual(store.choice, .sample)
        XCTAssertEqual(store.shown, .sample)
        store.choice = .plain
        XCTAssertEqual(defaults.string(forKey: AppBackground.choiceKey), "plain")
        XCTAssertEqual(AppBackground(defaults: defaults, folder: folder).choice, .plain)
    }

    func testAPickedPhotoIsSavedMadeSmallerAndShown() throws {
        let (store, defaults, folder) = makeStore()
        XCTAssertTrue(store.setPhoto(photoData(width: 4800, height: 1200)))
        XCTAssertEqual(store.choice, .photo)
        XCTAssertEqual(store.shown, .photo)
        let photo = try XCTUnwrap(store.photo)
        XCTAssertEqual(max(photo.size.width * photo.scale, photo.size.height * photo.scale), AppBackground.maxSide, accuracy: 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.photoURL.path))

        // Opening the app again shows the same photo.
        let reopened = AppBackground(defaults: defaults, folder: folder)
        XCTAssertEqual(reopened.choice, .photo)
        XCTAssertNotNil(reopened.photo)

        reopened.removePhoto()
        XCTAssertNil(reopened.photo)
        XCTAssertEqual(reopened.choice, .sample)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reopened.photoURL.path))
    }

    func testAMissingPhotoFallsBackToTheSample() {
        let (_, defaults, folder) = makeStore()
        defaults.set("photo", forKey: AppBackground.choiceKey)
        let store = AppBackground(defaults: defaults, folder: folder)
        XCTAssertEqual(store.choice, .sample)
        XCTAssertEqual(store.shown, .sample)
        XCTAssertFalse(store.setPhoto(Data("not a picture".utf8)))
        XCTAssertNil(store.photo)
    }
}

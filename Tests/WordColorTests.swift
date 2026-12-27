import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

/// NX081-xcode27: coloured words can be read on a light and on a dark page.
/// The measure is the one of the pictures: 4.5 to 1 for words, 3 to 1 for the grey ones.
final class WordColorTests: XCTestCase {
    func testColouredWordsCanBeRead() {
        guard #available(iOS 27, *) else { return }
        for (style, page) in [(UIUserInterfaceStyle.light, UIColor.white), (.dark, UIColor(white: 0.15, alpha: 1))] {
            for (name, color) in [("red", Seaglass.uiRed), ("orange", Seaglass.uiOrange), ("green", Seaglass.uiGreen), ("teal", Seaglass.uiTeal),
                                  ("purple", Seaglass.uiPurple), ("blue", Seaglass.uiBlue)] {
                XCTAssertGreaterThanOrEqual(contrast(color, on: page, style), 4.5, "\(name), \(style == .light ? "light" : "dark")")
            }
        }
        XCTAssertGreaterThanOrEqual(contrast(.secondaryLabel, on: .white, .light), 3)
    }

    /// The glass of the bars isn't white: these are its colours in the pictures of run 354, from the first pane's address to the greenest bar
    /// below. Blue and red words lie on it, and blue ones also on the grey buttons of iOS's questions.
    func testBlueAndRedWordsCanBeReadOnTheBars() {
        guard #available(iOS 27, *) else { return }
        for (red, green, blue) in [(210, 230, 254), (234, 234, 238), (214, 230, 222)] {
            let bar = UIColor(red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
            XCTAssertGreaterThanOrEqual(contrast(Seaglass.uiAccent, on: bar, .light), 4.5, "blue on \(red), \(green), \(blue)")
            XCTAssertGreaterThanOrEqual(contrast(Seaglass.uiRed, on: bar, .light), 4.5, "red on \(red), \(green), \(blue)")
        }
        XCTAssertGreaterThanOrEqual(contrast(Seaglass.uiAccent, on: UIColor(white: 218 / 255, alpha: 1), .light), 4.5)
        for style in [UIUserInterfaceStyle.light, .dark] {
            XCTAssertGreaterThanOrEqual(contrast(Seaglass.uiOnAccent, on: Seaglass.uiAccent, style), 4.5)
            XCTAssertGreaterThanOrEqual(contrast(.white, on: UIColor(Seaglass.redFill), style), 4.5)
        }
    }

    /// Red words on the buttons of iOS's questions. The greys are those buttons on an iPhone with iOS 27.2.1, 26 December 2026: of a question
    /// at its button (in the dark look with the glass of `QuestionRed`, over the file list), and of one in the middle of the screen.
    func testTheRedWordOfAQuestionCanBeRead() {
        for (style, greys) in [(UIUserInterfaceStyle.dark, [(76, 74, 73), (80, 80, 81)]), (.light, [(214, 219, 222), (195, 195, 198)])] {
            for (red, green, blue) in greys {
                let button = UIColor(red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
                XCTAssertGreaterThanOrEqual(contrast(Seaglass.uiQuestionRed, on: button, style), 4.5, "\(style == .light ? "light" : "dark"), \(red)")
            }
        }
    }

    private struct Asking: View {
        let atTheButton: Bool
        @State private var asks = false
        var body: some View {
            Group {
                if atTheButton { Text("Page").confirmationDialog("Delete “note.txt”?", isPresented: $asks, titleVisibility: .visible) { buttons } }
                else { Text("Page").alert("Delete “note.txt”?", isPresented: $asks) { buttons } }
            }
            .onAppear { asks = true }
        }
        @ViewBuilder private var buttons: some View {
            Button("Delete", role: .destructive) {}
            Button("Keep both") {}
            Button("Cancel", role: .cancel) {}
        }
    }

    @MainActor func testQuestionSurvivesRefusedCustomization() throws {
        let question = UIAlertController(title: "Confirm", message: nil, preferredStyle: .alert)
        let delete = UIAlertAction(title: "Delete", style: .destructive)
        let cancel = UIAlertAction(title: "Cancel", style: .cancel)
        question.addAction(delete)
        question.addAction(cancel)
        let missing = "nxUnavailableActionProperty"
        XCTAssertFalse(QuestionRed.color(question, key: missing))
        XCTAssertNil(QuestionRed.value(of: delete, key: missing))
        XCTAssertEqual(question.actions.map(\.title), ["Delete", "Cancel"])
        XCTAssertTrue(delete.isEnabled && cancel.isEnabled)
    }

    /// The app has only to ask, in both kinds of iOS's questions. The other words keep iOS's own colour. In the dark look a question at
    /// its button also gets iOS's darker glass, in the light look it keeps the usual one.
    @MainActor func testEveryQuestionComesWithTheClearRed() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("Before iOS 27 a question keeps iOS's own red") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let before = scene.keyWindow
        for (atTheButton, look) in [(true, UIUserInterfaceStyle.dark), (true, .light), (false, .dark), (false, .light)] {
            let window = UIWindow(windowScene: scene), root = UIHostingController(rootView: Asking(atTheButton: atTheButton))
            window.overrideUserInterfaceStyle = look
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer { window.isHidden = true; before?.makeKey() }
            for _ in 0..<250 where root.presentedViewController?.isBeingPresented ?? true { try await Task.sleep(nanoseconds: 20_000_000) }
            let question = try XCTUnwrap(root.presentedViewController as? UIAlertController, "the question came")
            let delete = try XCTUnwrap(question.actions.first { $0.title == "Delete" }), keep = try XCTUnwrap(question.actions.first { $0.title == "Keep both" })
            guard let color = QuestionRed.value(of: delete) else {
                XCTAssertTrue(delete.isEnabled && keep.isEnabled)
                XCTAssertFalse(QuestionRed.color(question), "a supported customization still needs the expected colour")
                question.dismiss(animated: false)
                continue
            }
            for style in [UIUserInterfaceStyle.light, .dark] {
                let traits = UITraitCollection(userInterfaceStyle: style)
                XCTAssertEqual(color.resolvedColor(with: traits), Seaglass.uiQuestionRed.resolvedColor(with: traits))
            }
            XCTAssertNil(QuestionRed.value(of: keep))
            if atTheButton {
                let bubble = try XCTUnwrap(question.popoverPresentationController, "this question comes at its button")
                XCTAssertEqual(bubble.traitOverrides.contains(UITraitAccessibilityContrast.self), look == .dark, look == .dark ? "dark" : "light")
                if look == .dark { XCTAssertEqual(question.traitCollection.accessibilityContrast, .high, "the question gets it from there") }
            }
            question.dismiss(animated: false)
            for _ in 0..<100 where root.presentedViewController != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        }
    }

    private func contrast(_ color: UIColor, on page: UIColor, _ style: UIUserInterfaceStyle) -> CGFloat {
        let traits = UITraitCollection(userInterfaceStyle: style)
        func parts(_ color: UIColor) -> [CGFloat] {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return [red, green, blue, alpha]
        }
        let below = parts(page), above = parts(color)
        func light(_ parts: [CGFloat]) -> CGFloat {
            let linear = parts.prefix(3).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        // A see-through grey is mixed with the page that it lies on.
        let mixed = (0..<3).map { above[$0] * above[3] + below[$0] * (1 - above[3]) }
        let pair = [light(mixed), light(below)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }
}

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

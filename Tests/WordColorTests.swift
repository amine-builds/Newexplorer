import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

/// NX081-xcode27: red, orange, green and teal words can be read on a light and on a dark page.
/// The measure is the one of the pictures: 4.5 to 1 for words, 3 to 1 for the grey ones.
final class WordColorTests: XCTestCase {
    func testColouredWordsCanBeRead() {
        guard #available(iOS 27, *) else { return }
        for (style, page) in [(UIUserInterfaceStyle.light, UIColor.white), (.dark, UIColor(white: 0.15, alpha: 1))] {
            for (name, color) in [("red", Seaglass.uiRed), ("orange", Seaglass.uiOrange), ("green", Seaglass.uiGreen), ("teal", Seaglass.uiTeal)] {
                XCTAssertGreaterThanOrEqual(contrast(color, on: page, style), 4.5, "\(name), \(style == .light ? "light" : "dark")")
            }
        }
        XCTAssertGreaterThanOrEqual(contrast(.secondaryLabel, on: .white, .light), 3)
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

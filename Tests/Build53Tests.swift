import XCTest
@testable import Newexplorer

/// Build 53: an icon until the PC is connected (Build 76: the broken chain, no plug), and nothing starts by itself.
@MainActor
final class Build53Tests: XCTestCase {
    func testTheIconIsTheBrokenChainUntilConnected() {
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: false, wifiReady: false), "conn-off")
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: true, wifiReady: false), "cable.connector.horizontal")
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: false, wifiReady: true), "wifi")
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: true, wifiReady: true), "cable.connector.horizontal")
    }

    func testTheWiFiSwitchIsOffWhenTheAppStarts() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "Build53Tests"))
        defaults.removePersistentDomain(forName: "Build53Tests")
        defaults.set(true, forKey: USBSettings.wifiLinkKey)
        let settings = USBSettings(defaults: defaults)
        XCTAssertFalse(settings.wifiLink)
        defaults.removePersistentDomain(forName: "Build53Tests")
    }
}

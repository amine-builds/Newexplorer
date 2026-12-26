import XCTest
@testable import Newexplorer

/// Build 52: the Wi-Fi switch works without USB Cable Mode, clearer status, more Wi-Fi lanes.
@MainActor
final class Build52Tests: XCTestCase {
    func testTheTopLineSaysWhichConnectionIsOn() {
        XCTAssertEqual(USBBridgeStatusText.headline(usbPeer: "MSI", usbOn: true, wifiOn: true, wifiReady: true, wifiPC: "MSI"),
                       "Connected to MSI over USB")
        XCTAssertEqual(USBBridgeStatusText.headline(usbPeer: nil, usbOn: false, wifiOn: true, wifiReady: true, wifiPC: "MSI"),
                       "Connected to MSI over Wi-Fi")
        XCTAssertEqual(USBBridgeStatusText.headline(usbPeer: nil, usbOn: false, wifiOn: true, wifiReady: false, wifiPC: "MSI"),
                       "Connecting to MSI over Wi-Fi…")
        XCTAssertEqual(USBBridgeStatusText.headline(usbPeer: nil, usbOn: true, wifiOn: false, wifiReady: false, wifiPC: nil),
                       "USB Cable Mode Active")
        XCTAssertEqual(USBBridgeStatusText.headline(usbPeer: nil, usbOn: false, wifiOn: false, wifiReady: false, wifiPC: nil),
                       "USB Cable Mode Off")
    }

    func testStoppingUSBStopsTheLocalServerWhenWiFiIsOff() throws {
        let settings = USBSettings.shared
        let wasOn = settings.wifiLink
        settings.wifiLink = false
        defer { settings.wifiLink = wasOn }
        let bridge = USBBridgeService.shared
        bridge.stopAll()
        try bridge.start(iphonePort: 0, reversePort: 0)
        XCTAssertTrue(bridge.isRunning)
        XCTAssertTrue(bridge.isServing)
        XCTAssertFalse(bridge.wifiLinkActive)
        bridge.stop()
        XCTAssertFalse(bridge.isRunning)
        XCTAssertFalse(bridge.isServing)
        XCTAssertEqual(bridge.iphonePort, 0)
    }

    func testTheWiFiSwitchAloneDoesNotStartUSB() {
        let bridge = USBBridgeService.shared
        bridge.stopAll()
        bridge.refreshWiFiLink()
        XCTAssertFalse(bridge.isRunning)
        XCTAssertNil(bridge.connectedPeer)
    }

    func testThePCGetsMoreWaitingConnections() {
        XCTAssertEqual(PhoneWiFiLink.defaultSlots, 8)
    }

    func testPingsAreOnlyForWiFi() {
        XCTAssertTrue(WebDAVSession.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(WebDAVSession.isLoopbackHost("localhost"))
        XCTAssertTrue(WebDAVSession.isLoopbackHost("127.1.2.3"))
        XCTAssertFalse(WebDAVSession.isLoopbackHost("192.168.100.6"))
        // Names that only begin like an address of this iPhone.
        for name in ["127.local", "127.0.0.1.local", "127.0.0.1.example.com", "127.0.0", "127.0.0.256", "127.0.0.+1", "127..0.1", "127.",
                     "127.0.0.09", "127.0.0.010", "127.00.0.1"] {
            XCTAssertFalse(WebDAVSession.isLoopbackHost(name), name)
        }
        XCTAssertFalse(WebDAVSession.isLoopbackHost(nil))
    }
}

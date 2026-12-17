import XCTest
@testable import Newexplorer

/// Build 74: the plug indicator shows not connected, USB, Wi-Fi through Companion, SMB or SFTP over SSH.
@MainActor
final class ConnectionIndicatorTests: XCTestCase {
    func testNothingOpenShowsAGreyPlug() {
        let routes = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [nil, nil])
        XCTAssertEqual(routes, [])
        XCTAssertEqual(ConnectionIndicator.symbol(routes), "powerplug")
        XCTAssertEqual(ConnectionIndicator.tag(routes), "None")
        XCTAssertEqual(ConnectionIndicator.label(routes), "Not connected")
    }

    func testEachOfTheFourRoutesShowsItsOwnIconAndWord() {
        let cases: [(ConnectionRoute, String, String, String)] = [
            (.usb, "cable.connector.horizontal", "USB", "Connected: USB"),
            (.companionWiFi, "wifi", "Wi-Fi", "Connected: Wi-Fi through Companion to your PC"),
            (.smb, "network", "SMB", "Connected: Wi-Fi through SMB"),
            (.sftp, "lock.shield", "SFTP", "Connected: SFTP over SSH"),
        ]
        for (route, symbol, tag, label) in cases {
            XCTAssertEqual(ConnectionIndicator.symbol([route]), symbol)
            XCTAssertEqual(ConnectionIndicator.tag([route]), tag)
            XCTAssertEqual(ConnectionIndicator.label([route]), label)
        }
        XCTAssertEqual(Set(ConnectionRoute.allCases.map(\.symbol)).count, 4, "every route needs a different icon")
    }

    func testTheCableAndTheWiFiLinkCountWithoutAnOpenPane() {
        XCTAssertEqual(ConnectionIndicator.routes(usbConnected: true, wifiLinkReady: false, paneRoutes: []), [.usb])
        XCTAssertEqual(ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: true, paneRoutes: []), [.companionWiFi])
    }

    func testSeveralRoutesShowTheFirstWithACount() {
        let routes = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [.sftp, .smb, .sftp, nil])
        XCTAssertEqual(routes, [.smb, .sftp], "each route counts once, in a fixed order")
        XCTAssertEqual(ConnectionIndicator.symbol(routes), "network")
        XCTAssertEqual(ConnectionIndicator.tag(routes), "SMB +1")
        XCTAssertEqual(ConnectionIndicator.label(routes), "Connected: Wi-Fi through SMB, SFTP over SSH")

        let all = ConnectionIndicator.routes(usbConnected: true, wifiLinkReady: true, paneRoutes: [.smb, .sftp])
        XCTAssertEqual(all, [.usb, .companionWiFi, .smb, .sftp])
        XCTAssertEqual(ConnectionIndicator.tag(all), "USB +3")
        XCTAssertEqual(ConnectionIndicator.label(all, usbPeer: "MSI", wifiPC: "MSI"),
                       "Connected: USB to MSI, Wi-Fi through Companion to MSI, Wi-Fi through SMB, SFTP over SSH")
    }

    func testACompanionSessionOnLoopbackIsTheCable() {
        XCTAssertEqual(ConnectionIndicator.route(companionHost: "127.0.0.1"), .usb)
        XCTAssertEqual(ConnectionIndicator.route(companionHost: "localhost"), .usb)
        XCTAssertEqual(ConnectionIndicator.route(companionHost: "192.168.1.20"), .companionWiFi)
        XCTAssertEqual(ConnectionIndicator.route(companionHost: nil), .companionWiFi)
    }

    func testLocalPlacesAreNotARoute() {
        XCTAssertNil(ConnectionIndicator.route(for: .appFiles))
        XCTAssertNil(ConnectionIndicator.route(for: .photos(nil)))
    }

    func testThePCBrowsingIconStaysOnlyForWiFiThroughCompanion() {
        XCTAssertEqual(ConnectionIndicator.symbol([.companionWiFi], pcBrowsing: true), "laptopcomputer.and.iphone")
        XCTAssertEqual(ConnectionIndicator.symbol([.usb, .companionWiFi], pcBrowsing: true), "cable.connector.horizontal")
        XCTAssertEqual(ConnectionIndicator.label([.companionWiFi], wifiPC: "MSI", pcBrowsing: true),
                       "Connected: Wi-Fi through Companion, MSI is browsing this iPhone")
    }

    /// The sheet's own status line keeps the Build 53 and 58 wording.
    func testTheConnectionSheetIconIsUnchanged() {
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: false, wifiReady: false), "powerplug")
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: true, wifiReady: false), "cable.connector.horizontal")
    }
}

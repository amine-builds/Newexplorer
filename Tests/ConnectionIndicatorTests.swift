import XCTest
@testable import Newexplorer

/// Build 74: the indicator shows not connected, USB, Wi-Fi through Companion, SMB or SFTP over SSH.
/// Build 76 (NX076-08): one line glyph per state on a soft tint; no plug and no badge.
@MainActor
final class ConnectionIndicatorTests: XCTestCase {
    /// Build 76 (NX076-08): no route is the grey broken chain.
    func testNothingConnectedIsAGreyBrokenChain() {
        let routes = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [nil, nil])
        XCTAssertEqual(routes, [])
        XCTAssertEqual(ConnectionIndicator.glyph(routes), .off)
        XCTAssertEqual(ConnectionIndicator.glyph(routes).asset, "conn-off")
        XCTAssertEqual(ConnectionIndicator.glyph(routes).tint, .grey)
        XCTAssertNil(ConnectionIndicator.glyph(routes).count)
        XCTAssertEqual(ConnectionIndicator.label(routes), "Not connected")
    }

    /// Build 76 (NX076-08): one glyph per state, green when a route is up; no plug anywhere.
    func testEachConnectedStateHasItsOwnGreenGlyph() {
        let cases: [([ConnectionRoute], Bool, ConnectionIndicator.Glyph, String)] = [
            ([.usb], false, .usb, "conn-usb"),
            ([.companionWiFi], false, .wifi, "conn-wifi"),
            ([.companionWiFi], true, .browsing, "conn-browse"),
            ([.smb], false, .smb, "conn-smb"),
            ([.sftp], false, .sftp, "conn-sftp"),
            ([.usb, .smb], false, .several(2), "conn-multi"),
            ([.usb, .companionWiFi, .smb, .sftp], false, .several(4), "conn-multi"),
        ]
        for (routes, browsing, glyph, asset) in cases {
            let shown = ConnectionIndicator.glyph(routes, pcBrowsing: browsing)
            XCTAssertEqual(shown, glyph, "\(routes)")
            XCTAssertEqual(shown.asset, asset)
            XCTAssertEqual(shown.tint, .green)
        }
        let all: [ConnectionIndicator.Glyph] = [.off, .waiting, .usb, .wifi, .browsing, .smb, .sftp, .several(2)]
        XCTAssertEqual(Set(all.map(\.asset)).count, all.count, "every state needs its own shape")
        XCTAssertFalse(all.contains { $0.asset.contains("plug") })
    }

    /// The images are vector templates in the asset catalog, so they take the tint in light and dark.
    func testEveryGlyphIsATemplateImageInTheCatalog() {
        let all: [ConnectionIndicator.Glyph] = [.off, .waiting, .usb, .wifi, .browsing, .smb, .sftp, .several(3)]
        for glyph in all {
            let image = UIImage(named: glyph.asset, in: Bundle(for: USBBridgeService.self), compatibleWith: nil)
            XCTAssertNotNil(image, glyph.asset)
            XCTAssertEqual(image?.renderingMode, .alwaysTemplate, glyph.asset)
        }
    }

    /// The count on the stacked panels is the live number of distinct routes, never the 2 in the drawing.
    func testTheCountIsLiveAndEachRouteCountsOnce() {
        XCTAssertEqual(ConnectionIndicator.glyph([.usb, .sftp]).count, "2")
        XCTAssertEqual(ConnectionIndicator.glyph([.usb, .companionWiFi, .smb]).count, "3")
        XCTAssertEqual(ConnectionIndicator.glyph([.usb, .companionWiFi, .smb, .sftp]).count, "4")
        XCTAssertEqual(ConnectionIndicator.Glyph.several(12).count, "9+")
        // A second pane on the same route is the same route.
        let routes = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [.smb, .smb])
        XCTAssertEqual(ConnectionIndicator.glyph(routes), .smb)
    }

    func testACableWithoutCompanionIsTheAmberHourglass() {
        XCTAssertTrue(ConnectionIndicator.cableOnly(usbModeOn: true, companionLinked: false, powerConnected: true))
        XCTAssertFalse(ConnectionIndicator.cableOnly(usbModeOn: false, companionLinked: false, powerConnected: true))
        XCTAssertFalse(ConnectionIndicator.cableOnly(usbModeOn: true, companionLinked: true, powerConnected: true))
        XCTAssertFalse(ConnectionIndicator.cableOnly(usbModeOn: true, companionLinked: false, powerConnected: false))

        XCTAssertEqual(ConnectionIndicator.glyph([], cableOnly: true), .waiting)
        XCTAssertEqual(ConnectionIndicator.glyph([], cableOnly: true).tint, .amber)
        XCTAssertEqual(ConnectionIndicator.glyph([], cableOnly: true).asset, "conn-wait")
        XCTAssertEqual(ConnectionIndicator.label([], cableOnly: true), "Cable in, PC Companion not linked")
        // A route that is up wins over the cable-only state.
        XCTAssertEqual(ConnectionIndicator.glyph([.smb], cableOnly: true), .smb)
    }


    /// Build 83 (section 7): when USB Cable Mode started automatically, a charger shows nothing;
    /// when started manually, the amber hourglass and label stay as before.
    func testAutomaticUSBModeHidesCableIconOnChargerWhileManualKeepsIt() {
        let autoCable = ConnectionIndicator.cableOnly(usbModeOn: true, startedAutomatically: true,
                                                      companionLinked: false, powerConnected: true)
        XCTAssertFalse(autoCable, "automatic USB mode on a charger must not show cable-only waiting state")
        XCTAssertEqual(ConnectionIndicator.glyph([], cableOnly: autoCable), .off)
        XCTAssertEqual(ConnectionIndicator.label([], cableOnly: autoCable), "Not connected")

        let manualCable = ConnectionIndicator.cableOnly(usbModeOn: true, startedAutomatically: false,
                                                        companionLinked: false, powerConnected: true)
        XCTAssertTrue(manualCable, "manual USB mode on a cable without Companion keeps the waiting state")
        XCTAssertEqual(ConnectionIndicator.glyph([], cableOnly: manualCable), .waiting)
        XCTAssertEqual(ConnectionIndicator.label([], cableOnly: manualCable), "Cable in, PC Companion not linked")
    }

    func testEachOfTheFourRoutesHasItsOwnGlyphAndWord() {
        let cases: [(ConnectionRoute, ConnectionIndicator.Glyph, String, String)] = [
            (.usb, .usb, "USB", "Connected: USB"),
            (.companionWiFi, .wifi, "Wi-Fi", "Connected: Wi-Fi through Companion to your PC"),
            (.smb, .smb, "SMB", "Connected: Wi-Fi through SMB"),
            (.sftp, .sftp, "SFTP", "Connected: SFTP over SSH"),
        ]
        for (route, glyph, tag, label) in cases {
            XCTAssertEqual(ConnectionIndicator.glyph(for: route), glyph)
            XCTAssertEqual(ConnectionIndicator.tag([route]), tag)
            XCTAssertEqual(ConnectionIndicator.label([route]), label)
        }
    }

    /// The details list each actual route and device; only Companion routes offer PC Connection.
    func testTheDetailsListEachRouteWithItsDeviceAndAccess() {
        let details = ConnectionIndicator.details([.usb, .companionWiFi, .smb, .sftp], usbPeer: "MSI", wifiPC: "MSI",
                                                  pcBrowsing: true,
                                                  panePeers: [(.smb, "NAS"), (.smb, "NAS"), (.smb, "MSI"), (.sftp, "pi"), (.usb, "MSI")])
        XCTAssertEqual(details.map(\.route), [.usb, .companionWiFi, .smb, .sftp])
        XCTAssertEqual(details.map(\.peers), [["MSI"], ["MSI"], ["NAS", "MSI"], ["pi"]])
        XCTAssertEqual(details.map(\.offersPCConnection), [true, true, false, false])
        XCTAssertEqual(details[1].access, "The PC Companion is linked over Wi-Fi and is browsing this iPhone now.")
        XCTAssertTrue(details[2].access.contains("can't open this iPhone's files"))
        XCTAssertTrue(details[3].access.contains("can't open this iPhone's files"))
        XCTAssertEqual(ConnectionIndicator.details([]), [])
    }

    /// Build 76 (NX076-08): the PIN check, capability probes and transfer status don't count as the PC browsing.
    func testOnlyRealRequestsCountAsThePCBrowsing() {
        for path in ["/_nx_usb/ping", "/_nx_usb/caps", "/_nx_usb/roots", "/_nx_usb/transfer-status",
                     "/_nx_usb/upload-status", "/_nx_usb/upload-cancel"] {
            XCTAssertFalse(USBBrowsingActivity.counts(path: path), path)
        }
        for path in ["/_nx_usb/files/list", "/_nx_usb/photos/albums", "/_nx_usb/files/download", "/dav/Photos"] {
            XCTAssertTrue(USBBrowsingActivity.counts(path: path), path)
        }
    }

    func testTheCableAndTheWiFiLinkCountWithoutAnOpenPane() {
        XCTAssertEqual(ConnectionIndicator.routes(usbConnected: true, wifiLinkReady: false, paneRoutes: []), [.usb])
        XCTAssertEqual(ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: true, paneRoutes: []), [.companionWiFi])
    }

    func testSeveralRoutesShowTheirCount() {
        let routes = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [.sftp, .smb, .sftp, nil])
        XCTAssertEqual(routes, [.smb, .sftp], "each route counts once, in a fixed order")
        XCTAssertEqual(ConnectionIndicator.glyph(routes), .several(2))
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

    func testThePCBrowsingGlyphStaysOnlyForWiFiThroughCompanion() {
        XCTAssertEqual(ConnectionIndicator.glyph([.companionWiFi], pcBrowsing: true), .browsing)
        XCTAssertEqual(ConnectionIndicator.glyph([.usb], pcBrowsing: true), .usb)
        XCTAssertEqual(ConnectionIndicator.glyph([.usb, .companionWiFi], pcBrowsing: true), .several(2))
        XCTAssertEqual(ConnectionIndicator.label([.companionWiFi], wifiPC: "MSI", pcBrowsing: true),
                       "Connected: Wi-Fi through Companion, MSI is browsing this iPhone")
    }

    /// The sheet's own status line keeps the Build 53 and 58 wording; not connected is the broken chain, never the plug.
    func testTheConnectionSheetIconIsTheBrokenChain() {
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: false, wifiReady: false), "conn-off")
        XCTAssertFalse(USBBridgeStatusText.icon(usbConnected: false, wifiReady: false, pcBrowsing: false).contains("plug"))
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: true, wifiReady: false), "cable.connector.horizontal")
    }
}

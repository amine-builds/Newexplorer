import SwiftUI
import XCTest
@testable import Newexplorer

/// Build 74/76/83: connection indicator states, automatic USB charger rule (section 7),
/// and multi-connection side-by-side icons with active highlighting (section 4 of WORK-part3-repairs).
@MainActor
final class ConnectionIndicatorTests: XCTestCase {
    /// Build 76 (NX076-08): no route is the grey broken chain.
    func testNothingConnectedIsAGreyBrokenChain() {
        let routes = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [nil, nil])
        XCTAssertEqual(routes, [])
        XCTAssertEqual(ConnectionIndicator.glyph(routes), .off)
        XCTAssertEqual(ConnectionIndicator.glyph(routes).asset, "conn-off")
        XCTAssertEqual(ConnectionIndicator.glyph(routes).tint, .grey)
        XCTAssertEqual(ConnectionIndicator.label(routes), "Not connected")
    }

    /// Build 76/83: single states keep their own green glyph; two or more routes use `.multi` with no number or conn-multi.
    func testEachConnectedStateHasItsOwnGreenGlyph() {
        let singles: [([ConnectionRoute], Bool, ConnectionIndicator.Glyph, String)] = [
            ([.usb], false, .usb, "conn-usb"),
            ([.companionWiFi], false, .wifi, "conn-wifi"),
            ([.companionWiFi], true, .browsing, "conn-browse"),
            ([.smb], false, .smb, "conn-smb"),
            ([.sftp], false, .sftp, "conn-sftp"),
        ]
        for (routes, browsing, glyph, asset) in singles {
            let shown = ConnectionIndicator.glyph(routes, pcBrowsing: browsing)
            XCTAssertEqual(shown, glyph, "\(routes)")
            XCTAssertEqual(shown.asset, asset)
            XCTAssertEqual(shown.tint, .green)
        }
        let two = ConnectionIndicator.glyph([.usb, .smb], active: [.usb])
        XCTAssertEqual(two, .multi(routes: [.usb, .smb], active: [.usb]))
        XCTAssertNil(two.asset)
        XCTAssertEqual(two.tint, .green)

        let four = ConnectionIndicator.glyph([.sftp, .usb, .smb, .companionWiFi], active: [.sftp])
        XCTAssertEqual(four, .multi(routes: [.usb, .companionWiFi, .smb, .sftp], active: [.sftp]))
        XCTAssertEqual(four.tint, .green)

        let allSingles: [ConnectionIndicator.Glyph] = [.off, .waiting, .usb, .wifi, .browsing, .smb, .sftp]
        let assets = allSingles.compactMap(\.asset)
        XCTAssertEqual(Set(assets).count, allSingles.count, "every single state needs its own shape")
        XCTAssertFalse(assets.contains { $0.contains("plug") || $0.contains("multi") })
    }

    /// The images are vector templates in the asset catalog, so they take the tint in light and dark.
    func testEveryGlyphIsATemplateImageInTheCatalog() {
        let all: [ConnectionIndicator.Glyph] = [.off, .waiting, .usb, .wifi, .browsing, .smb, .sftp]
        for glyph in all {
            let asset = try! XCTUnwrap(glyph.asset)
            let image = UIImage(named: asset, in: Bundle(for: USBBridgeService.self), compatibleWith: nil)
            XCTAssertNotNil(image, asset)
            XCTAssertEqual(image?.renderingMode, .alwaysTemplate, asset)
        }
    }

    /// Build 83 (section 4): two, three, or four routes show each route once in fixed order, never a count.
    func testMultipleRoutesEachAppearOnceInOrderWithExactSlotGeometry() {
        let dup = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [.smb, .smb])
        XCTAssertEqual(ConnectionIndicator.glyph(dup), .smb)

        let two = ConnectionIndicator.multiSlotGeometry(count: 2)
        XCTAssertEqual(two.slotWidth, 30)
        XCTAssertEqual(two.slotHeight, 30)
        XCTAssertEqual(two.iconSize, 20)
        XCTAssertEqual(two.edge, 3)

        let three = ConnectionIndicator.multiSlotGeometry(count: 3)
        XCTAssertEqual(three.slotWidth, 27)
        XCTAssertEqual(three.slotHeight, 30)
        XCTAssertEqual(three.iconSize, 19)
        XCTAssertEqual(three.edge, 3)

        let four = ConnectionIndicator.multiSlotGeometry(count: 4)
        XCTAssertEqual(four.slotWidth, 27)
        XCTAssertEqual(four.slotHeight, 30)
        XCTAssertEqual(four.iconSize, 19)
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

    /// Build 83 (section 4, rules 3-4, 6-7): active route selection, VoiceOver, details "In use now", and narrow bar title hiding.
    func testActiveRouteSelectionCoversAllRequiredScenarios() {
        // 1. Cable + Wi-Fi without an open folder -> cable is marked (route next copy takes).
        let cableAndWifi = ConnectionIndicator.routes(usbConnected: true, wifiLinkReady: true, paneRoutes: [])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: cableAndWifi, visiblePaneRoutes: [nil, nil]), [.usb])

        // 2. Open PC folder over Wi-Fi (activeLink) with cable plugged in -> Wi-Fi is marked.
        let wifiFolderRoute = ConnectionIndicator.route(companionLink: .wifi)
        XCTAssertEqual(wifiFolderRoute, .companionWiFi)
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: cableAndWifi, visiblePaneRoutes: [wifiFolderRoute, nil]),
                       [.companionWiFi])

        // 3. Copy from a Windows share to the PC over the cable while Wi-Fi is connected -> cable and share both marked.
        let threeRoutes = ConnectionIndicator.routes(usbConnected: true, wifiLinkReady: true, paneRoutes: [.smb])
        XCTAssertEqual(threeRoutes, [.usb, .companionWiFi, .smb])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: threeRoutes, visiblePaneRoutes: [.smb, nil],
                                                        transferRoutes: [.smb, .usb]),
                       [.usb, .smb])

        // 4. Two panes with different connections -> both marked.
        let twoPanes = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [.smb, .sftp])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: twoPanes, visiblePaneRoutes: [.smb, .sftp]),
                       [.smb, .sftp])

        // 5. Tab mode with another connection in a background tab -> both connected, only front tab marked active.
        let allTabs = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [.smb, .sftp])
        XCTAssertEqual(allTabs, [.smb, .sftp])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: allTabs, visiblePaneRoutes: [.sftp]),
                       [.sftp])

        // 6. All four connected -> each appears once in fixed order.
        let allFour = ConnectionIndicator.routes(usbConnected: true, wifiLinkReady: true,
                                                 paneRoutes: [.sftp, .smb, .sftp, .usb, .companionWiFi])
        XCTAssertEqual(allFour, [.usb, .companionWiFi, .smb, .sftp])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: allFour, visiblePaneRoutes: [.sftp, nil]),
                       [.sftp])

        // VoiceOver names all connections and marks active ones; details sheet marks inUse.
        let spoken = ConnectionIndicator.label(threeRoutes, active: [.usb, .smb], usbPeer: "MSI", wifiPC: "MSI")
        XCTAssertEqual(spoken, "Connected: USB to MSI (in use), Wi-Fi through Companion to MSI, Wi-Fi through SMB (in use)")
        let details = ConnectionIndicator.details(threeRoutes, active: [.usb, .smb], usbPeer: "MSI", wifiPC: "MSI",
                                                  panePeers: [(.smb, "NAS")])
        XCTAssertEqual(details.map(\.inUse), [true, false, true])

        // Narrow screen with 4 icons hides "NewExplorer" instead of shrinking buttons.
        XCTAssertFalse(ConnectionIndicator.showsTitle(barWidth: 320, routeCount: 4, working: false, titleWidth: 105))
        XCTAssertTrue(ConnectionIndicator.showsTitle(barWidth: 430, routeCount: 4, working: false, titleWidth: 105))
    }

    /// Build 85: there is always some space between the word and the sign. When it gets narrow the word gets smaller, down to 0.72, and then it goes.
    func testB85TheWordAndTheSignDoNotTouch() {
        XCTAssertGreaterThanOrEqual(ConnectionIndicator.titleGap, 8)
        let word: CGFloat = 99
        for width in stride(from: CGFloat(320), through: 960, by: 1) {
            for (count, working) in [(0, false), (1, true), (2, false), (3, true), (4, false), (4, true)] {
                guard ConnectionIndicator.showsTitle(barWidth: width, routeCount: count, working: working, titleWidth: word) else { continue }
                let shown = min(word, ConnectionIndicator.titleSpace(barWidth: width, routeCount: count, working: working))
                XCTAssertGreaterThanOrEqual(shown, word * 0.72 - 0.01)
                // The left button, the word, the space, what turns, the sign, three buttons, the gaps and the edges.
                let all = 44 + 8 + shown + ConnectionIndicator.titleGap + (working ? 28 : 0) + ConnectionIndicator.pillWidth(routeCount: count) + 3 * (8 + 44) + 8
                XCTAssertLessThanOrEqual(all, width + 0.01, "\(count) at \(width)")
            }
        }
        XCTAssertEqual(ConnectionIndicator.titleSpace(barWidth: 440, routeCount: 4, working: false), 92, "a little less than the word has on its own")
    }

    #if os(iOS)
    /// Build 85: a bubble asks once for the size of its words, without a width. The answer has to be as high as the words are when their lines break.
    func testB85TheBubbleIsAsHighAsItsWords() {
        let bubbles = [
            ConnectionIndicator.Bubble(title: "Not connected", lines: ["Your PCs are under My devices, at the top left."]),
            ConnectionIndicator.Bubble(title: "Connected", lines: ["Workshop PC with a long name: Cable, in use now. Wi-Fi is ready.", "WORKSHOP: SMB, in use now.",
                                                                   "printer.example.com: SFTP is open."]),
            ConnectionIndicator.Bubble(title: "Wi-Fi didn’t answer", lines: ["The cable stays in use. Copies go on."], failed: true),
            ConnectionIndicator.Bubble(title: "PC", lines: []),
        ]
        func size(_ view: some View) -> CGSize {
            let host = UIHostingController(rootView: view)
            host.safeAreaRegions = []
            return host.sizeThatFits(in: CGSize(width: 2000, height: 5000))
        }
        for letters in [DynamicTypeSize.xSmall, .large, .xxxLarge, .accessibility2, .accessibility5] {
            var broke = 0
            for bubble in bubbles {
                let view = ConnectionBubbleView(bubble: bubble).environment(\.dynamicTypeSize, letters), when = "\(bubble.title), \(letters)"
                let asked = size(view.fixedSize()), needed = size(view.frame(width: asked.width).fixedSize(horizontal: false, vertical: true))
                XCTAssertEqual(asked.height, needed.height, accuracy: 1.5, when)
                XCTAssertGreaterThanOrEqual(asked.width, 180 + 32, when)
                XCTAssertLessThanOrEqual(asked.width, 300 + 32.5, when)
                let oneLine = size(Text("Ag").font(.subheadline).environment(\.dynamicTypeSize, letters).fixedSize()).height
                if asked.height > 24 + oneLine * CGFloat(bubble.lines.count + 2) { broke += 1 }
            }
            if letters >= .large { XCTAssertGreaterThan(broke, 0, "a line has to break here, or the test says nothing: \(letters)") }
        }
    }
    #endif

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

    /// Build 85: with Wi-Fi chosen by hand it is marked, also while nothing is open. Without the choice the cable comes first, as before.
    func testAChosenWiFiIsMarkedWhileTheCableIsIn() {
        let both: [ConnectionRoute] = [.usb, .companionWiFi]
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: both, visiblePaneRoutes: [nil, nil], wantsWiFi: true), [.companionWiFi])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: both, visiblePaneRoutes: [nil, nil]), [.usb])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: [.usb], visiblePaneRoutes: [nil, nil], wantsWiFi: true), [.usb], "without Wi-Fi the cable is used")
        // What still runs over the cable keeps its mark, and Wi-Fi gets none before something uses it.
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: both, visiblePaneRoutes: [nil], transferRoutes: [.usb], wantsWiFi: true), [.usb],
                       "a copy that is still on the cable")
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: both, visiblePaneRoutes: [nil], pcBrowsing: true, wantsWiFi: true), [.usb])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: both + [.smb], visiblePaneRoutes: [.smb], wantsWiFi: true), [.smb])
        XCTAssertEqual(ConnectionIndicator.activeRoutes(routes: both, visiblePaneRoutes: [.companionWiFi], transferRoutes: [.usb], wantsWiFi: true), Set(both),
                       "both really are in use")
    }

    /// Build 85: after a change to Wi-Fi the way back is always there, also while something still uses the cable or both ways.
    func testB85TheWayBackIsAlwaysThere() {
        let both: [ConnectionRoute] = [.usb, .companionWiFi]
        for active in [[.companionWiFi], [.usb], both, [.smb], []] as [[ConnectionRoute]] {
            XCTAssertEqual(ConnectionIndicator.otherWay(routes: both + [.smb], active: Set(active), wantsWiFi: true), .usb, "\(active)")
        }
        XCTAssertEqual(ConnectionIndicator.otherWay(routes: both, active: [.usb], wantsWiFi: false), .companionWiFi)
        XCTAssertEqual(ConnectionIndicator.otherWay(routes: both, active: [.companionWiFi], wantsWiFi: false), .usb)
        XCTAssertEqual(ConnectionIndicator.otherWay(routes: both + [.smb], active: [.smb], wantsWiFi: false), .companionWiFi, "the cable is next anyway")
        XCTAssertNil(ConnectionIndicator.otherWay(routes: [.usb, .smb], active: [.usb], wantsWiFi: true))
    }

    /// Build 85: the bubble under the sign has a few words: the device, the way in use, and what else is ready.
    func testTheBubbleSaysTheDeviceAndItsWays() {
        func bubble(_ routes: [ConnectionRoute], active: Set<ConnectionRoute>, panes: [(ConnectionRoute, String)] = [], browsing: Bool = false) -> ConnectionIndicator.Bubble {
            ConnectionIndicator.bubble(ConnectionIndicator.details(routes, active: active, usbPeer: routes.contains(.usb) ? "Living-room PC" : nil,
                                                                   wifiPC: "Living-room PC", panePeers: panes), browsing: browsing)
        }
        XCTAssertEqual(bubble([.usb, .companionWiFi], active: [.usb]), .init(title: "Living-room PC", lines: ["Cable, in use now. Wi-Fi is ready."]))
        XCTAssertEqual(bubble([.usb, .companionWiFi], active: [.companionWiFi]), .init(title: "Living-room PC", lines: ["Wi-Fi, in use now. Cable is ready."]))
        XCTAssertEqual(bubble([.companionWiFi], active: [.companionWiFi], browsing: true),
                       .init(title: "Living-room PC", lines: ["Wi-Fi, in use now.", "The PC is browsing this iPhone now."]))
        XCTAssertEqual(bubble([.usb, .smb, .sftp], active: [.smb], panes: [(.smb, "NAS"), (.sftp, "pi")]),
                       .init(title: "Connected", lines: ["Living-room PC: Cable is ready.", "NAS: SMB, in use now.", "pi: SFTP is open."]))
    }

    func testTheBubbleSaysWhatASwitchDoes() {
        let toWiFi = WaySwitch.Try(pc: "a", link: .wifi, otherStays: true)
        XCTAssertEqual(ConnectionIndicator.bubble([], trying: toWiFi), .init(title: "Connecting over Wi-Fi…", lines: ["The cable stays in use until it works."]))
        XCTAssertEqual(ConnectionIndicator.bubble([], no: .init(of: toWiFi, words: "")),
                       .init(title: "Wi-Fi didn’t answer", lines: ["The cable stays in use. Copies go on."], failed: true))
        let alone = WaySwitch.Try(pc: "a", link: .wifi)
        XCTAssertEqual(ConnectionIndicator.bubble([], trying: alone), .init(title: "Connecting over Wi-Fi…", lines: []))
        XCTAssertTrue(ConnectionIndicator.bubble([], no: .init(of: alone, words: "")).failed)
        XCTAssertEqual(ConnectionIndicator.marks(trying: toWiFi, no: nil), [.companionWiFi: .trying])
        XCTAssertEqual(ConnectionIndicator.marks(trying: nil, no: .init(of: toWiFi, words: "")), [.companionWiFi: .failed])
        XCTAssertEqual(ConnectionIndicator.marks(trying: nil, no: nil), [:])
    }

    /// A PC that simply isn't there is no error.
    func testTheBubbleWithNothingConnected() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        XCTAssertEqual(ConnectionIndicator.bubble([]).title, "Not connected")
        XCTAssertEqual(ConnectionIndicator.bubble([], offline: (name: "Office laptop", seen: nil), now: now),
                       .init(title: "Not connected", lines: ["Office laptop: not seen yet."]))
        let seen = ConnectionIndicator.bubble([], offline: (name: "Office laptop", seen: now.addingTimeInterval(-60)), now: now)
        XCTAssertTrue(seen.lines[0].hasPrefix("Office laptop: last seen "), seen.lines[0])
        XCTAssertFalse(seen.failed)
        XCTAssertEqual(ConnectionIndicator.bubble([], cableOnly: true).title, ConnectionIndicator.label([], cableOnly: true))
    }

    /// The details list each actual route with its devices.
    func testTheDetailsListEachRouteWithItsDevices() {
        let details = ConnectionIndicator.details([.usb, .companionWiFi, .smb, .sftp], active: [.usb],
                                                  usbPeer: "MSI", wifiPC: "MSI",
                                                  panePeers: [(.smb, "NAS"), (.smb, "NAS"), (.smb, "MSI"), (.sftp, "pi"), (.usb, "MSI")])
        XCTAssertEqual(details.map(\.route), [.usb, .companionWiFi, .smb, .sftp])
        XCTAssertEqual(details.map(\.peers), [["MSI"], ["MSI"], ["NAS", "MSI"], ["pi"]])
        XCTAssertEqual(details.map(\.inUse), [true, false, false, false])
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

    func testSeveralRoutesShowIconsWithoutAnyNumber() {
        let routes = ConnectionIndicator.routes(usbConnected: false, wifiLinkReady: false, paneRoutes: [.sftp, .smb, .sftp, nil])
        XCTAssertEqual(routes, [.smb, .sftp], "each route counts once, in a fixed order")
        XCTAssertEqual(ConnectionIndicator.glyph(routes, active: [.smb]), .multi(routes: [.smb, .sftp], active: [.smb]))
        XCTAssertEqual(ConnectionIndicator.tag(routes), "SMB, SFTP")
        XCTAssertEqual(ConnectionIndicator.label(routes, active: [.smb]),
                       "Connected: Wi-Fi through SMB (in use), SFTP over SSH")

        let all = ConnectionIndicator.routes(usbConnected: true, wifiLinkReady: true, paneRoutes: [.smb, .sftp])
        XCTAssertEqual(all, [.usb, .companionWiFi, .smb, .sftp])
        XCTAssertEqual(ConnectionIndicator.tag(all), "USB, Wi-Fi, SMB, SFTP")
        XCTAssertEqual(ConnectionIndicator.label(all, active: [.usb], usbPeer: "MSI", wifiPC: "MSI"),
                       "Connected: USB to MSI (in use), Wi-Fi through Companion to MSI, Wi-Fi through SMB, SFTP over SSH")
    }

    func testLocalPlacesAreNotARoute() {
        XCTAssertNil(ConnectionIndicator.route(for: .appFiles))
        XCTAssertNil(ConnectionIndicator.route(for: .photos(nil)))
    }

    func testThePCBrowsingGlyphStaysOnlyForWiFiThroughCompanion() {
        XCTAssertEqual(ConnectionIndicator.glyph([.companionWiFi], pcBrowsing: true), .browsing)
        XCTAssertEqual(ConnectionIndicator.glyph([.usb], pcBrowsing: true), .usb)
        XCTAssertEqual(ConnectionIndicator.glyph([.usb, .companionWiFi], active: [.usb], pcBrowsing: true),
                       .multi(routes: [.usb, .companionWiFi], active: [.usb]))
        XCTAssertEqual(ConnectionIndicator.label([.companionWiFi], wifiPC: "MSI", pcBrowsing: true),
                       "Connected: Wi-Fi through Companion, MSI is browsing this iPhone")
    }

    /// Build 83 (last points, #1): when both cable and Wi-Fi are connected and the PC browses,
    /// only the cable is marked in use and the browsing words stand at the cable; with Wi-Fi only,
    /// behavior matches today.
    func testPCBrowsingMarksCableWhenBothConnectedAndWiFiWhenOnlyWiFiConnected() {
        let both: [ConnectionRoute] = [.usb, .companionWiFi]
        let activeBoth = ConnectionIndicator.activeRoutes(routes: both, visiblePaneRoutes: [nil], pcBrowsing: true)
        XCTAssertEqual(activeBoth, [.usb], "cable wins over Wi-Fi when the PC browses this iPhone")
        let labelBoth = ConnectionIndicator.label(both, active: activeBoth, usbPeer: "MSI", wifiPC: "MSI", pcBrowsing: true)
        XCTAssertEqual(labelBoth, "Connected: USB, MSI is browsing this iPhone (in use), Wi-Fi through Companion to MSI")
        let detailsBoth = ConnectionIndicator.details(both, active: activeBoth, usbPeer: "MSI", wifiPC: "MSI")
        XCTAssertEqual(detailsBoth.map(\.inUse), [true, false])

        let wifiOnly: [ConnectionRoute] = [.companionWiFi]
        let activeWiFi = ConnectionIndicator.activeRoutes(routes: wifiOnly, visiblePaneRoutes: [nil], pcBrowsing: true)
        XCTAssertEqual(activeWiFi, [.companionWiFi])
        XCTAssertEqual(ConnectionIndicator.glyph(wifiOnly, active: activeWiFi, pcBrowsing: true), .browsing)
        XCTAssertEqual(ConnectionIndicator.label(wifiOnly, active: activeWiFi, wifiPC: "MSI", pcBrowsing: true),
                       "Connected: Wi-Fi through Companion, MSI is browsing this iPhone")
    }

    /// Build 83 (review repair 2, rules 2-3): a folder counts as over the cable only while `usbOutboundReady`,
    /// so pulling the cable leaves only the green Wi-Fi icon even if a pane still holds a loopback session;
    /// and the foreground 2-second cable watcher runs only while in front with a peer and tunnel.
    func testStaleCableFolderDoesNotKeepUSBIconWhenCableIsOut() async throws {
        // Minimal loopback Companion so we have a real Companion WebDAVSession on 127.0.0.1.
        let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(Darwin.listen(s, 8), 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(s, $0, &len) }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        let stopFlag = NSLock()
        var listenFD = s
        defer {
            let f = stopFlag.withLock { let old = listenFD; listenFD = -1; return old }
            if f >= 0 { Darwin.close(f) }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let ls = stopFlag.withLock { listenFD }
                guard ls >= 0 else { return }
                let c = Darwin.accept(ls, nil, nil)
                if c < 0 { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { Darwin.close(c) }
                    var buf = [UInt8](repeating: 0, count: 4096)
                    let n = Darwin.recv(c, &buf, buf.count, 0)
                    guard n > 0 else { return }
                    let head = String(decoding: buf[0..<n], as: UTF8.self)
                    let isOptions = head.hasPrefix("OPTIONS ")
                    let body = isOptions ? Data() : Data(#"{"protocol":1,"version":"2.0.83","hostname":"TestPC","root_name":"Shared","features":["fast-list"]}"#.utf8)
                    var lines = ["HTTP/1.1 200 OK"]
                    if isOptions {
                        lines += ["DAV: 1, 2", "X-NewExplorer-Companion: 1", "X-NewExplorer-Version: 2.0.83", "X-NewExplorer-Capabilities: fast-list"]
                    } else {
                        lines.append("Content-Type: application/json")
                    }
                    lines += ["Content-Length: \(body.count)", "Connection: close"]
                    let raw = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
                    raw.withUnsafeBytes { ptr in
                        if let base = ptr.baseAddress { _ = Darwin.send(c, base, raw.count, 0) }
                    }
                }
            }
        }

        let session = try await WebDAVSession.connect(url: "http://127.0.0.1:\(port)", link: .usb, auth: .none)
        defer { session.disconnect() }
        let loc = Location.webdav(session, "/")

        XCTAssertEqual(ConnectionIndicator.route(for: loc, usbConnected: true), .usb)
        XCTAssertNil(ConnectionIndicator.route(for: loc, usbConnected: false),
                     "a stale cable folder must not report .usb after the cable is out")

        let routesAfterUnplug = ConnectionIndicator.routes(
            usbConnected: false, wifiLinkReady: true,
            paneRoutes: [ConnectionIndicator.route(for: loc, usbConnected: false)]
        )
        let activeAfterUnplug = ConnectionIndicator.activeRoutes(
            routes: routesAfterUnplug,
            visiblePaneRoutes: [ConnectionIndicator.route(for: loc, usbConnected: false)]
        )
        XCTAssertEqual(routesAfterUnplug, [.companionWiFi])
        XCTAssertEqual(activeAfterUnplug, [.companionWiFi])
        XCTAssertEqual(ConnectionIndicator.glyph(routesAfterUnplug, active: activeAfterUnplug), .wifi)
        XCTAssertEqual(ConnectionIndicator.glyph(routesAfterUnplug, active: activeAfterUnplug).tint, .green)

        XCTAssertTrue(USBBridgeService.shouldWatchCable(inBackground: false, hasPeer: true, hasTunnel: true))
        XCTAssertFalse(USBBridgeService.shouldWatchCable(inBackground: true, hasPeer: true, hasTunnel: true))
        XCTAssertFalse(USBBridgeService.shouldWatchCable(inBackground: false, hasPeer: false, hasTunnel: true))
        XCTAssertFalse(USBBridgeService.shouldWatchCable(inBackground: false, hasPeer: true, hasTunnel: false))
    }

    /// The sheet's own status line keeps the Build 53 and 58 wording; not connected is the broken chain, never the plug.
    func testTheConnectionSheetIconIsTheBrokenChain() {
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: false, wifiReady: false), "conn-off")
        XCTAssertFalse(USBBridgeStatusText.icon(usbConnected: false, wifiReady: false, pcBrowsing: false).contains("plug"))
        XCTAssertEqual(USBBridgeStatusText.icon(usbConnected: true, wifiReady: false), "cable.connector.horizontal")
    }
}

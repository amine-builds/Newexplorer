import Foundation
import SwiftUI
import UIKit

/// Build 74: the indicator at the top of the screen shows one of five states:
/// not connected, USB (Companion over the cable), Wi-Fi through Companion, Wi-Fi through SMB, or SFTP over SSH.
/// It only reflects what is already open. It starts no connection and sends nothing.
///
/// Build 75 (NX075-11), Amine's decision: option B, with a broken chain for not connected.
/// - Nothing connected: a grey broken chain, no badge.
/// - Connected: the plug with a small corner badge for the route (USB, Wi-Fi through Companion, PC browsing
///   this iPhone, SMB, SFTP), or the number of links when two or more are up. Green, or amber when USB
///   Cable Mode is on and a cable is in but the PC Companion isn't linked.
/// No word is shown beside the icon.
enum ConnectionRoute: Int, CaseIterable, Comparable {
    case usb, companionWiFi, smb, sftp

    static func < (lhs: ConnectionRoute, rhs: ConnectionRoute) -> Bool { lhs.rawValue < rhs.rawValue }

    var symbol: String {
        switch self {
        case .usb: return "cable.connector.horizontal"
        case .companionWiFi: return "wifi"
        case .smb: return "network"
        case .sftp: return "lock.shield"
        }
    }

    /// The short word for this route (VoiceOver and the diagnostics report; not shown beside the icon).
    var tag: String {
        switch self {
        case .usb: return "USB"
        case .companionWiFi: return "Wi-Fi"
        case .smb: return "SMB"
        case .sftp: return "SFTP"
        }
    }

    /// The words VoiceOver reads for this route.
    var spoken: String {
        switch self {
        case .usb: return "USB"
        case .companionWiFi: return "Wi-Fi through Companion"
        case .smb: return "Wi-Fi through SMB"
        case .sftp: return "SFTP over SSH"
        }
    }
}

enum ConnectionIndicator {
    /// Build 75 (NX075-11): the plug is shown only when something is connected.
    static let baseSymbol = "powerplug"
    static let offTag = "None"

    /// How the indicator looks (Amine's decision: option B, broken chain for not connected).
    enum Tint: Equatable { case grey, amber, green }
    enum Badge: Equatable {
        /// An SF Symbol for the one route that is up.
        case symbol(String)
        /// The number of links that are up, two or more.
        case count(Int)
    }
    enum Look: Equatable {
        case brokenChain
        case plug(Badge, Tint)

        var tint: Tint {
            switch self {
            case .brokenChain: return .grey
            case let .plug(_, tint): return tint
            }
        }
    }

    /// Nothing connected is the broken chain; a cable in with USB Cable Mode on but no Companion is the
    /// amber plug with the cable badge; anything connected is the green plug with its badge.
    static func look(_ routes: [ConnectionRoute], pcBrowsing: Bool = false, cableOnly: Bool = false) -> Look {
        guard let first = routes.first else {
            return cableOnly ? .plug(.symbol(ConnectionRoute.usb.symbol), .amber) : .brokenChain
        }
        if routes.count > 1 { return .plug(.count(routes.count), .green) }
        return .plug(.symbol(symbol([first], pcBrowsing: pcBrowsing)), .green)
    }

    /// USB Cable Mode is on and a power cable is in, but no PC Companion is linked over it. iOS can't tell
    /// a PC from a charger, so this only means "a cable is in" while USB Cable Mode waits for the PC.
    static func cableOnly(usbModeOn: Bool, companionLinked: Bool, powerConnected: Bool) -> Bool {
        usbModeOn && !companionLinked && powerConnected
    }

    /// The route a pane's location uses, or nil for local places, Photos and plain WebDAV servers.
    /// A Companion session on a loopback address runs through the USB cable; any other Companion session is Wi-Fi.
    static func route(for location: Location) -> ConnectionRoute? {
        switch location {
        case .share: return .smb
        case .sftp: return .sftp
        case let .webdav(session, _):
            guard session.capabilities.isCompanion else { return nil }
            // Build 75 (NX075-05): the route requests go over now, which can be Wi-Fi after the cable came out.
            return route(companionHost: session.activeHost)
        default: return nil
        }
    }

    static func route(companionHost host: String?) -> ConnectionRoute {
        WebDAVSession.isLoopbackHost(host) ? .usb : .companionWiFi
    }

    /// Every active route once, in order: USB, Wi-Fi through Companion, SMB, SFTP.
    static func routes(usbConnected: Bool, wifiLinkReady: Bool, paneRoutes: [ConnectionRoute?]) -> [ConnectionRoute] {
        var found = Set(paneRoutes.compactMap { $0 })
        if usbConnected { found.insert(.usb) }
        if wifiLinkReady { found.insert(.companionWiFi) }
        return found.sorted()
    }

    /// The badge icon for the first route. While the PC browses this iPhone over Wi-Fi only, the laptop-and-iPhone icon shows.
    static func symbol(_ routes: [ConnectionRoute], pcBrowsing: Bool = false) -> String {
        guard let first = routes.first else { return baseSymbol }
        if first == .companionWiFi && pcBrowsing { return "laptopcomputer.and.iphone" }
        return first.symbol
    }

    /// The word beside the icon, with a count when more than one route is open, such as "USB +1".
    static func tag(_ routes: [ConnectionRoute]) -> String {
        guard let first = routes.first else { return offTag }
        return routes.count > 1 ? "\(first.tag) +\(routes.count - 1)" : first.tag
    }

    static func label(_ routes: [ConnectionRoute], usbPeer: String? = nil, wifiPC: String? = nil, pcBrowsing: Bool = false,
                      cableOnly: Bool = false) -> String {
        guard !routes.isEmpty else { return cableOnly ? "Cable in, PC Companion not linked" : "Not connected" }
        let parts = routes.map { route -> String in
            switch route {
            case .usb: return usbPeer.map { "USB to \($0)" } ?? "USB"
            case .companionWiFi:
                let name = wifiPC ?? "your PC"
                return pcBrowsing ? "Wi-Fi through Companion, \(name) is browsing this iPhone" : "Wi-Fi through Companion to \(name)"
            default: return route.spoken
            }
        }
        return "Connected: " + parts.joined(separator: ", ")
    }
}


/// The indicator at the top of the screen (Amine's decision: option B, broken chain for not connected).
/// The icon stays the one accessible element, so UI tests still find the image "connection-status".
struct ConnectionIndicatorBadge: View {
    let routes: [ConnectionRoute]
    let pcBrowsing: Bool
    let usbPeer: String?
    let wifiPC: String?
    var cableOnly = false

    private var look: ConnectionIndicator.Look {
        ConnectionIndicator.look(routes, pcBrowsing: pcBrowsing, cableOnly: cableOnly)
    }

    private var color: Color {
        switch look.tint {
        case .grey: return .secondary
        case .amber: return .orange
        case .green: return .green
        }
    }

    var body: some View {
        icon
            .font(.system(size: 17, weight: .regular))
            .foregroundStyle(color)
            .accessibilityLabel(ConnectionIndicator.label(routes, usbPeer: usbPeer, wifiPC: wifiPC,
                                                          pcBrowsing: pcBrowsing, cableOnly: cableOnly))
            .accessibilityIdentifier("connection-status")
            .frame(minWidth: 32, minHeight: 44)
    }

    @ViewBuilder private var icon: some View {
        switch look {
        case .brokenChain:
            Image(uiImage: BrokenChainIcon.image)
                .renderingMode(.template)
                .resizable()
                .frame(width: 20, height: 20)
        case let .plug(badge, _):
            Image(systemName: ConnectionIndicator.baseSymbol)
                .overlay(alignment: .bottomTrailing) {
                    BadgeView(badge: badge, color: color)
                        .offset(x: 7, y: 5)
                        .accessibilityHidden(true)
                }
        }
    }

    /// The small round badge in the corner of the plug.
    private struct BadgeView: View {
        let badge: ConnectionIndicator.Badge
        let color: Color

        var body: some View {
            ZStack {
                Circle().fill(Color(uiColor: .secondarySystemBackground))
                Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5)
                switch badge {
                case let .symbol(name):
                    Image(systemName: name).font(.system(size: 8, weight: .semibold))
                case let .count(count):
                    Text(verbatim: count > 9 ? "9+" : String(count)).font(.system(size: 10, weight: .semibold)).monospacedDigit()
                }
            }
            .foregroundStyle(color)
            .frame(width: 15, height: 15)
        }
    }
}

/// Build 75 (NX075-11): a broken chain, drawn here because the SF Symbols the app can rely on on iOS 18 have no
/// broken chain. Two links pulled apart with two small cracks, as a template image so it takes the tint.
enum BrokenChainIcon {
    static let image: UIImage = {
        let size = CGSize(width: 24, height: 24)
        let drawn = UIGraphicsImageRenderer(size: size).image { _ in
            UIColor.black.setStroke()
            path().stroke()
        }
        return drawn.withRenderingMode(.alwaysTemplate)
    }()

    static func path() -> UIBezierPath {
        let p = UIBezierPath()
        // Left link, open towards the gap.
        p.move(to: CGPoint(x: 10, y: 9))
        p.addLine(to: CGPoint(x: 6.5, y: 9))
        p.addArc(withCenter: CGPoint(x: 6.5, y: 12), radius: 3, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
        p.addLine(to: CGPoint(x: 10, y: 15))
        // Right link, open towards the gap.
        p.move(to: CGPoint(x: 14, y: 9))
        p.addLine(to: CGPoint(x: 17.5, y: 9))
        p.addArc(withCenter: CGPoint(x: 17.5, y: 12), radius: 3, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: true)
        p.addLine(to: CGPoint(x: 14, y: 15))
        // The cracks.
        p.move(to: CGPoint(x: 12, y: 4.5))
        p.addLine(to: CGPoint(x: 12, y: 6.5))
        p.move(to: CGPoint(x: 12, y: 17.5))
        p.addLine(to: CGPoint(x: 12, y: 19.5))
        p.apply(CGAffineTransform(translationX: 12, y: 12).rotated(by: -.pi / 4).translatedBy(x: -12, y: -12))
        p.lineWidth = 2
        p.lineCapStyle = .round
        p.lineJoinStyle = .round
        return p
    }
}

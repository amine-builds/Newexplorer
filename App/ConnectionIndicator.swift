import Foundation
import SwiftUI

/// Build 74: the plug indicator at the top of the screen shows one of five states:
/// not connected, USB (Companion over the cable), Wi-Fi through Companion, Wi-Fi through SMB, or SFTP over SSH.
/// It only reflects what is already open. It starts no connection and sends nothing.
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

    /// The short word shown beside the icon.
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
    static let offSymbol = "powerplug"
    static let offTag = "None"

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

    /// The icon for the first route. While the PC browses this iPhone over Wi-Fi only, the existing laptop-and-iPhone icon stays.
    static func symbol(_ routes: [ConnectionRoute], pcBrowsing: Bool = false) -> String {
        guard let first = routes.first else { return offSymbol }
        if first == .companionWiFi && pcBrowsing { return "laptopcomputer.and.iphone" }
        return first.symbol
    }

    /// The word beside the icon, with a count when more than one route is open, such as "USB +1".
    static func tag(_ routes: [ConnectionRoute]) -> String {
        guard let first = routes.first else { return offTag }
        return routes.count > 1 ? "\(first.tag) +\(routes.count - 1)" : first.tag
    }

    static func label(_ routes: [ConnectionRoute], usbPeer: String? = nil, wifiPC: String? = nil, pcBrowsing: Bool = false) -> String {
        guard !routes.isEmpty else { return "Not connected" }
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


/// The plug and its word at the top of the screen. The icon stays the one accessible element,
/// so UI tests still find the image "connection-status".
struct ConnectionIndicatorBadge: View {
    let routes: [ConnectionRoute]
    let pcBrowsing: Bool
    let usbPeer: String?
    let wifiPC: String?

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: ConnectionIndicator.symbol(routes, pcBrowsing: pcBrowsing))
                .accessibilityLabel(ConnectionIndicator.label(routes, usbPeer: usbPeer, wifiPC: wifiPC, pcBrowsing: pcBrowsing))
                .accessibilityIdentifier("connection-status")
            Text(ConnectionIndicator.tag(routes))
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .foregroundStyle(routes.isEmpty ? Color.secondary : Color.green)
        .frame(minWidth: 32, minHeight: 44)
    }
}

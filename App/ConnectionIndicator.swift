import Foundation
import SwiftUI
import UIKit

/// Build 74: the indicator at the top of the screen shows one of five states:
/// not connected, USB (Companion over the cable), Wi-Fi through Companion, Wi-Fi through SMB, or SFTP over SSH.
/// It only reflects what is already open. It starts no connection and sends nothing.
///
/// Build 75 (NX075-11), Amine's decision: option B, with a broken chain for not connected.
/// - Nothing connected: a grey broken chain, no badge.
/// - Connected: the base icon with a small corner badge for the route (USB, Wi-Fi through Companion, PC browsing
///   this iPhone, SMB, SFTP), or the number of links when two or more are up. Green, or amber when USB
///   Cable Mode is on and a cable is in but the PC Companion isn't linked.
/// No word is shown beside the icon.
///
/// Build 76 (NX076-08): no plug and no corner badge. One glyph per state, drawn from the 24-unit line icons in
/// App/Assets.xcassets (conn-*), on a soft tint inside a 44 x 44 pt button:
/// grey broken chain (no route), amber hourglass (USB Cable Mode waits for Companion with a cable in),
/// green USB trident, Wi-Fi arcs, monitor and phone (the PC is browsing this iPhone over Wi-Fi), shared folder
/// on a network line (SMB), shield with keyhole (SFTP), or stacked panels with the live number of routes.
/// A tap opens the details: the actual device, route and access for each route, with PC Connection for Companion.
enum ConnectionRoute: Int, CaseIterable, Comparable {
    case usb, companionWiFi, smb, sftp

    static func < (lhs: ConnectionRoute, rhs: ConnectionRoute) -> Bool { lhs.rawValue < rhs.rawValue }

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
    static let offTag = "None"

    enum Tint: Equatable { case grey, amber, green }

    /// Build 76 (NX076-08): what the toolbar shows. Each case is one vector template image in the asset catalog.
    enum Glyph: Equatable {
        case off, waiting, usb, wifi, browsing, smb, sftp
        /// Two or more distinct routes; the number is drawn by the app, never baked into the image.
        case several(Int)

        var asset: String {
            switch self {
            case .off: return "conn-off"
            case .waiting: return "conn-wait"
            case .usb: return "conn-usb"
            case .wifi: return "conn-wifi"
            case .browsing: return "conn-browse"
            case .smb: return "conn-smb"
            case .sftp: return "conn-sftp"
            case .several: return "conn-multi"
            }
        }

        var tint: Tint {
            switch self {
            case .off: return .grey
            case .waiting: return .amber
            default: return .green
            }
        }

        /// The number shown on the stacked panels, or nil.
        var count: String? {
            guard case let .several(n) = self else { return nil }
            return n > 9 ? "9+" : String(n)
        }
    }

    static func glyph(for route: ConnectionRoute) -> Glyph {
        switch route {
        case .usb: return .usb
        case .companionWiFi: return .wifi
        case .smb: return .smb
        case .sftp: return .sftp
        }
    }

    /// Nothing connected is the broken chain; a cable in with USB Cable Mode on but no Companion and no route is
    /// the amber hourglass; one route is its own glyph; two or more distinct routes are the stacked panels with
    /// the count. The monitor and phone shows only while the PC browses this iPhone over Wi-Fi, the one route up.
    static func glyph(_ routes: [ConnectionRoute], pcBrowsing: Bool = false, cableOnly: Bool = false) -> Glyph {
        guard let first = routes.first else { return cableOnly ? .waiting : .off }
        if routes.count > 1 { return .several(routes.count) }
        if first == .companionWiFi && pcBrowsing { return .browsing }
        return glyph(for: first)
    }

    /// USB Cable Mode is on and a power cable is in, but no PC Companion is linked over it. iOS can't tell
    /// a PC from a charger, so this only means "a cable is in" while USB Cable Mode waits for the PC.
    /// Build 83 (section 7): when USB Cable Mode started automatically, a power cable alone (e.g. a charger)
    /// shows nothing. When started manually by the user, the amber hourglass stays as before.
    static func cableOnly(usbModeOn: Bool, startedAutomatically: Bool = false, companionLinked: Bool, powerConnected: Bool) -> Bool {
        usbModeOn && !startedAutomatically && !companionLinked && powerConnected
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

    /// Build 76 (NX076-08): the device a pane's route reaches, for the details. Only reads what is already open.
    static func peer(for location: Location) -> String? {
        switch location {
        case let .share(share, _): return share.displayName
        case let .sftp(session, _): return session.displayName
        case let .webdav(session, _): return session.capabilities.isCompanion ? session.displayName : nil
        default: return nil
        }
    }

    /// Every active route once, in order: USB, Wi-Fi through Companion, SMB, SFTP.
    static func routes(usbConnected: Bool, wifiLinkReady: Bool, paneRoutes: [ConnectionRoute?]) -> [ConnectionRoute] {
        var found = Set(paneRoutes.compactMap { $0 })
        if usbConnected { found.insert(.usb) }
        if wifiLinkReady { found.insert(.companionWiFi) }
        return found.sorted()
    }

    /// The short word for the routes, with a count when more than one route is open, such as "USB +1".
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

    /// Build 76 (NX076-08): one row of the details for each route that is up.
    struct Detail: Equatable, Identifiable {
        let route: ConnectionRoute
        /// The devices this route reaches, each once.
        let peers: [String]
        /// What this route lets the other side do.
        let access: String
        var id: Int { route.rawValue }
        var title: String { route.spoken }
        /// Companion routes offer PC Connection. SMB and SFTP have no PC trust action.
        var offersPCConnection: Bool { route == .usb || route == .companionWiFi }
    }

    /// The details for the routes that are up. `panePeers` holds the device each open pane reaches.
    static func details(_ routes: [ConnectionRoute], usbPeer: String? = nil, wifiPC: String? = nil, pcBrowsing: Bool = false,
                        panePeers: [(ConnectionRoute, String)] = []) -> [Detail] {
        routes.map { route in
            var names: [String] = []
            func add(_ name: String?) {
                guard let name, !name.isEmpty, !names.contains(name) else { return }
                names.append(name)
            }
            switch route {
            case .usb: add(usbPeer)
            case .companionWiFi: add(wifiPC)
            default: break
            }
            for (r, name) in panePeers where r == route { add(name) }
            let access: String
            switch route {
            case .usb:
                access = "The PC Companion is linked over the cable."
            case .companionWiFi:
                access = pcBrowsing ? "The PC Companion is linked over Wi-Fi and is browsing this iPhone now."
                                    : "The PC Companion is linked over Wi-Fi."
            case .smb:
                access = "A shared folder you opened. It can't open this iPhone's files."
            case .sftp:
                access = "An SSH server you opened. It can't open this iPhone's files."
            }
            return Detail(route: route, peers: names, access: access)
        }
    }
}

/// Build 76 (NX076-08): the toolbar glyph on its soft tint. No animation, no badge, no word beside it.
struct ConnectionGlyphView: View {
    let glyph: ConnectionIndicator.Glyph
    var side: CGFloat = 36

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    static func color(_ tint: ConnectionIndicator.Tint) -> Color {
        switch tint {
        case .grey: return .secondary
        case .amber: return Seaglass.orange
        case .green: return Seaglass.green
        }
    }

    var body: some View {
        let color = Self.color(glyph.tint)
        let strong = reduceTransparency || contrast == .increased
        ZStack {
            RoundedRectangle(cornerRadius: side * 0.3, style: .continuous)
                .fill(color.opacity(strong ? 0.24 : 0.14))
            if contrast == .increased {
                RoundedRectangle(cornerRadius: side * 0.3, style: .continuous).strokeBorder(color, lineWidth: 1)
            }
            Image(glyph.asset)
                .renderingMode(.template)
                .resizable()
                .frame(width: side * 0.64, height: side * 0.64)
            if let count = glyph.count {
                // Centred in the front panel of the stacked-panels art (x 6.8-21.5, y 2.6-17.3 of 24).
                Text(verbatim: count)
                    .font(.system(size: side * 0.27, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.6)
                    .offset(x: side * 0.64 * 2.15 / 24, y: -side * 0.64 * 2.05 / 24)
            }
        }
        .foregroundStyle(color)
        .frame(width: side, height: side)
    }
}

/// Build 76 (NX076-08): the indicator at the top of the screen. A button with a 44 x 44 pt tap target that opens
/// the details. It keeps the identifier "connection-status" and the spoken label.
struct ConnectionIndicatorButton: View {
    let routes: [ConnectionRoute]
    let pcBrowsing: Bool
    let usbPeer: String?
    let wifiPC: String?
    var cableOnly = false
    var panePeers: [(ConnectionRoute, String)] = []
    let openPCConnection: () -> Void

    @State private var showingDetails = false
    @State private var openPCAfterDismiss = false

    private var glyph: ConnectionIndicator.Glyph {
        ConnectionIndicator.glyph(routes, pcBrowsing: pcBrowsing, cableOnly: cableOnly)
    }

    private var label: String {
        ConnectionIndicator.label(routes, usbPeer: usbPeer, wifiPC: wifiPC, pcBrowsing: pcBrowsing, cableOnly: cableOnly)
    }

    var body: some View {
        Button { showingDetails = true } label: {
            ConnectionGlyphView(glyph: glyph)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint("Shows the connection details")
        .accessibilityIdentifier("connection-status")
        .sheet(isPresented: $showingDetails, onDismiss: {
            // One sheet at a time: PC Connection opens once the details have closed.
            if openPCAfterDismiss { openPCAfterDismiss = false; openPCConnection() }
        }) {
            ConnectionDetailsSheet(glyph: glyph, label: label, cableOnly: cableOnly,
                                   details: ConnectionIndicator.details(routes, usbPeer: usbPeer, wifiPC: wifiPC,
                                                                        pcBrowsing: pcBrowsing, panePeers: panePeers)) {
                openPCAfterDismiss = true
                showingDetails = false
            }
        }
    }
}

/// Build 76 (NX076-08): the actual device, route and access for each route that is up. It only shows what is
/// already known; it starts no connection.
struct ConnectionDetailsSheet: View {
    let glyph: ConnectionIndicator.Glyph
    let label: String
    let cableOnly: Bool
    let details: [ConnectionIndicator.Detail]
    let openPCConnection: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        ConnectionGlyphView(glyph: glyph, side: 44).accessibilityHidden(true)
                        Text(label).font(.body.weight(.semibold))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("connection-details-summary")
                }
                if details.isEmpty {
                    Section {
                        Text(cableOnly
                             ? "A cable is in and USB Cable Mode is waiting for the PC Companion. A charger alone can't show that a PC is there."
                             : "Nothing is connected. Open PC Connection to link the PC Companion, or open a shared folder or SFTP server from the location menu.")
                            .foregroundStyle(.secondary)
                        pcButton
                    }
                }
                ForEach(details) { detail in
                    Section {
                        HStack(spacing: 12) {
                            ConnectionGlyphView(glyph: ConnectionIndicator.glyph(for: detail.route), side: 30)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(detail.title).font(.body.weight(.semibold))
                                if !detail.peers.isEmpty {
                                    Text(detail.peers.joined(separator: ", ")).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                        Text(detail.access).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("connection-detail-\(detail.route.tag)")
                }
                // Companion routes get the PC Connection shortcut once; SMB and SFTP have no PC trust action.
                if details.contains(where: \.offersPCConnection) {
                    Section { pcButton }
                }
            }
            .navigationTitle("Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .accessibilityIdentifier("connection-details")
        .solidInTheDark()
        .presentationDetents([.medium, .large])
    }

    private var pcButton: some View {
        Button("PC Connection", systemImage: "desktopcomputer") { openPCConnection() }
            .accessibilityIdentifier("connection-details-pc")
    }
}

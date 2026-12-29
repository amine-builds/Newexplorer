import Foundation
import SwiftUI
import UIKit

/// Build 74: the indicator at the top of the screen shows one of five states:
/// not connected, USB (Companion over the cable), Wi-Fi through Companion, Wi-Fi through SMB, or SFTP over SSH.
/// It only reflects what is already open. It starts no connection and sends nothing.
///
/// Build 76 (NX076-08): one vector template glyph per single state in App/Assets.xcassets (conn-*).
/// Build 83 (section 7 + multi-connection icon):
/// - Automatic USB Cable Mode on a charger alone shows nothing; manual USB Cable Mode keeps the amber hourglass.
/// - With two, three, or four connections, all their icons stand side by side in one pale-green field (no number),
///   highlighting every route currently in use with a filled Seaglass.green inner pill and Seaglass.onAccent glyph.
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

    /// The vector template asset name for this route.
    var asset: String {
        switch self {
        case .usb: return "conn-usb"
        case .companionWiFi: return "conn-wifi"
        case .smb: return "conn-smb"
        case .sftp: return "conn-sftp"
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

    /// What the toolbar shows. Zero or one route keeps its single vector glyph; two to four distinct routes
    /// show every connected route's glyph side by side with active routes highlighted (never a number).
    enum Glyph: Equatable {
        case off, waiting, usb, wifi, browsing, smb, sftp
        case multi(routes: [ConnectionRoute], active: Set<ConnectionRoute>)

        /// Asset name for single-icon states; nil for `.multi` (which draws each route's `route.asset`).
        var asset: String? {
            switch self {
            case .off: return "conn-off"
            case .waiting: return "conn-wait"
            case .usb: return "conn-usb"
            case .wifi: return "conn-wifi"
            case .browsing: return "conn-browse"
            case .smb: return "conn-smb"
            case .sftp: return "conn-sftp"
            case .multi: return nil
            }
        }

        var tint: Tint {
            switch self {
            case .off: return .grey
            case .waiting: return .amber
            default: return .green
            }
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

    /// Nothing connected is the broken chain; manual USB Cable Mode with a cable in and no Companion is the
    /// amber hourglass; one route is its own glyph (or monitor-and-phone while PC browses over Wi-Fi); two to
    /// four distinct routes show every icon side by side with active ones highlighted.
    static func glyph(_ routes: [ConnectionRoute], active: Set<ConnectionRoute> = [],
                      pcBrowsing: Bool = false, cableOnly: Bool = false) -> Glyph {
        let unique = Array(Set(routes)).sorted()
        guard let first = unique.first else { return cableOnly ? .waiting : .off }
        if unique.count > 1 {
            let validActive = active.intersection(Set(unique))
            return .multi(routes: unique, active: validActive)
        }
        if first == .companionWiFi && pcBrowsing { return .browsing }
        return glyph(for: first)
    }

    /// Build 83 (section 7): when USB Cable Mode started automatically, a power cable alone (e.g. a charger)
    /// shows nothing. When started manually by the user, the amber hourglass stays as before.
    static func cableOnly(usbModeOn: Bool, startedAutomatically: Bool = false, companionLinked: Bool, powerConnected: Bool) -> Bool {
        usbModeOn && !startedAutomatically && !companionLinked && powerConnected
    }

    /// The route a pane's location uses, or nil for local places, Photos and plain WebDAV servers.
    /// Build 83 (review repair 2, rule 3): a folder counts as over the cable only while `usbConnected`
    /// (`usbOutboundReady`) is true; a stale cable session never keeps the USB icon lit after unplug.
    static func route(for location: Location, usbConnected: Bool = true) -> ConnectionRoute? {
        switch location {
        case .share: return .smb
        case .sftp: return .sftp
        case let .webdav(session, _):
            guard session.capabilities.isCompanion else { return nil }
            let current = route(companionHost: session.activeHost)
            if current == .usb && !usbConnected {
                return session.ownLink == .wifi ? .companionWiFi : nil
            }
            return current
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

    /// Every connected route once, in fixed order: USB, Wi-Fi through Companion, SMB, SFTP.
    static func routes(usbConnected: Bool, wifiLinkReady: Bool, paneRoutes: [ConnectionRoute?]) -> [ConnectionRoute] {
        var found = Set(paneRoutes.compactMap { $0 })
        if usbConnected { found.insert(.usb) }
        if wifiLinkReady { found.insert(.companionWiFi) }
        return found.sorted()
    }

    /// When the PC browses this iPhone, the cable is used if connected, otherwise Wi-Fi.
    private static func browsingRoute(connected: Set<ConnectionRoute>) -> ConnectionRoute? {
        if connected.contains(.usb) { return .usb }
        if connected.contains(.companionWiFi) { return .companionWiFi }
        return nil
    }

    /// Build 83 (section 4, rules 3-4): which connected routes are currently in use.
    /// Every route used by a visible pane (both panes in split mode; front tab only in tab mode), a running
    /// transfer (origin, destination, or PC-initiated transfer), or live PC browsing counts as in use.
    /// When nothing uses the PC and nothing else is in use, marks the route the next PC copy will take:
    /// cable first, else Wi-Fi.
    static func activeRoutes(routes: [ConnectionRoute], visiblePaneRoutes: [ConnectionRoute?],
                             transferRoutes: [ConnectionRoute] = [], pcBrowsing: Bool = false) -> Set<ConnectionRoute> {
        let connected = Set(routes)
        var active = Set<ConnectionRoute>()
        for r in visiblePaneRoutes.compactMap({ $0 }) where connected.contains(r) {
            active.insert(r)
        }
        for r in transferRoutes where connected.contains(r) {
            active.insert(r)
        }
        if pcBrowsing, let route = browsingRoute(connected: connected) {
            active.insert(route)
        }
        if active.isEmpty {
            if connected.contains(.usb) {
                active.insert(.usb)
            } else if connected.contains(.companionWiFi) {
                active.insert(.companionWiFi)
            }
        }
        return active
    }

    /// Build 83 (section 4, rule 2): exact pill geometry from ICON-connections.png.
    static func multiSlotGeometry(count: Int, side: CGFloat = 36) -> (slotWidth: CGFloat, slotHeight: CGFloat, iconSize: CGFloat, edge: CGFloat, spacing: CGFloat) {
        let scale = side / 36
        let slotW: CGFloat = (count <= 2 ? 30 : 27) * scale
        let slotH: CGFloat = 30 * scale
        let icon: CGFloat = (count <= 2 ? 20 : 19) * scale
        let edge: CGFloat = 3 * scale
        let spacing: CGFloat = 2 * scale
        return (slotW, slotH, icon, edge, spacing)
    }

    /// Total visual width of the connection indicator pill at `side = 36`.
    static func pillWidth(routeCount: Int, side: CGFloat = 36) -> CGFloat {
        guard routeCount > 1 else { return max(side, 44) }
        let g = multiSlotGeometry(count: routeCount, side: side)
        return g.edge * 2 + CGFloat(routeCount) * g.slotWidth + CGFloat(max(routeCount - 1, 0)) * g.spacing
    }

    /// Build 83 (section 4, rule 6): determines whether "NewExplorer" fits beside the toolbar buttons
    /// without truncating or squeezing any button. It shrinks down to `minScale` first, then disappears.
    static func showsTitle(barWidth: CGFloat, routeCount: Int, working: Bool,
                           titleWidth: CGFloat, minScale: CGFloat = 0.72) -> Bool {
        // Left icon + leading/trailing padding + 3 fixed 44pt buttons + HStack gaps (+ ProgressView when busy).
        let fixedWidth: CGFloat = 18 + 24 + 132 + 32 + (working ? 28 : 0) + pillWidth(routeCount: routeCount)
        let remaining = barWidth - fixedWidth
        return remaining >= titleWidth * minScale
    }

    /// The short words for the connected routes, without any number.
    static func tag(_ routes: [ConnectionRoute]) -> String {
        let unique = Array(Set(routes)).sorted()
        guard !unique.isEmpty else { return offTag }
        return unique.map(\.tag).joined(separator: ", ")
    }

    /// VoiceOver label: for zero or one route keeps the exact single-route wording; for two or more routes
    /// names every connected route and states which ones are in use (rule 7).
    static func label(_ routes: [ConnectionRoute], active: Set<ConnectionRoute> = [],
                      usbPeer: String? = nil, wifiPC: String? = nil, pcBrowsing: Bool = false,
                      cableOnly: Bool = false) -> String {
        let unique = Array(Set(routes)).sorted()
        guard !unique.isEmpty else { return cableOnly ? "Cable in, PC Companion not linked" : "Not connected" }
        let markActive = unique.count > 1
        let browsingOn = pcBrowsing ? browsingRoute(connected: Set(unique)) : nil
        let parts = unique.map { route -> String in
            let base: String
            switch route {
            case .usb:
                if browsingOn == .usb {
                    let name = usbPeer ?? wifiPC ?? "your PC"
                    base = "USB, \(name) is browsing this iPhone"
                } else {
                    base = usbPeer.map { "USB to \($0)" } ?? "USB"
                }
            case .companionWiFi:
                let name = wifiPC ?? "your PC"
                base = browsingOn == .companionWiFi ? "Wi-Fi through Companion, \(name) is browsing this iPhone" : "Wi-Fi through Companion to \(name)"
            default: base = route.spoken
            }
            return (markActive && active.contains(route)) ? "\(base) (in use)" : base
        }
        return "Connected: " + parts.joined(separator: ", ")
    }

    /// Build 76 (NX076-08) & Build 83 (section 4, rule 7): one row of the details for each connected route.
    struct Detail: Equatable, Identifiable {
        let route: ConnectionRoute
        /// The devices this route reaches, each once.
        let peers: [String]
        /// What this route lets the other side do.
        let access: String
        /// True when this route is currently in use (shows "In use now" in the details sheet).
        let inUse: Bool
        var id: Int { route.rawValue }
        var title: String { route.spoken }
        /// Companion routes offer PC Connection. SMB and SFTP have no PC trust action.
        var offersPCConnection: Bool { route == .usb || route == .companionWiFi }
    }

    /// The details for the routes that are up. `panePeers` holds the device each open pane reaches.
    static func details(_ routes: [ConnectionRoute], active: Set<ConnectionRoute> = [],
                        usbPeer: String? = nil, wifiPC: String? = nil, pcBrowsing: Bool = false,
                        panePeers: [(ConnectionRoute, String)] = []) -> [Detail] {
        let unique = Array(Set(routes)).sorted()
        let browsingOn = pcBrowsing ? browsingRoute(connected: Set(unique)) : nil
        return unique.map { route in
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
                access = browsingOn == .usb ? "The PC Companion is linked over the cable and is browsing this iPhone now."
                                            : "The PC Companion is linked over the cable."
            case .companionWiFi:
                access = browsingOn == .companionWiFi ? "The PC Companion is linked over Wi-Fi and is browsing this iPhone now."
                                                      : "The PC Companion is linked over Wi-Fi."
            case .smb:
                access = "A shared folder you opened. It can't open this iPhone's files."
            case .sftp:
                access = "An SSH server you opened. It can't open this iPhone's files."
            }
            return Detail(route: route, peers: names, access: access, inUse: active.contains(route))
        }
    }
}

/// Build 76 (NX076-08) & Build 83 (section 4): single glyph or multi-connection pill on a soft tint.
/// No animation, no badge, no number.
struct ConnectionGlyphView: View {
    let glyph: ConnectionIndicator.Glyph
    var side: CGFloat = 36
    var highlighted: Bool = false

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
        let corner = side * 0.3

        switch glyph {
        case let .multi(routes, active):
            let g = ConnectionIndicator.multiSlotGeometry(count: routes.count, side: side)
            let innerCorner = max(corner - g.edge, 4)
            HStack(spacing: g.spacing) {
                ForEach(routes, id: \.self) { route in
                    let isOn = active.contains(route)
                    ZStack {
                        if isOn {
                            RoundedRectangle(cornerRadius: innerCorner, style: .continuous)
                                .fill(Seaglass.green)
                        }
                        Image(route.asset)
                            .renderingMode(.template)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: g.iconSize, height: g.iconSize)
                            .foregroundStyle(isOn ? Seaglass.onAccent : Seaglass.green)
                    }
                    .frame(width: g.slotWidth, height: g.slotHeight)
                }
            }
            .padding(g.edge)
            .frame(height: side)
            .background(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(Seaglass.green.opacity(strong ? 0.24 : 0.14))
            )
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(Seaglass.green, lineWidth: 1)
                }
            }
        default:
            ZStack {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(highlighted ? color : color.opacity(strong ? 0.24 : 0.14))
                if contrast == .increased && !highlighted {
                    RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(color, lineWidth: 1)
                }
                if let asset = glyph.asset {
                    Image(asset)
                        .renderingMode(.template)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: side * 0.64, height: side * 0.64)
                }
            }
            .foregroundStyle(highlighted ? Seaglass.onAccent : color)
            .frame(width: side, height: side)
        }
    }
}

/// Build 76 (NX076-08) & Build 83 (section 4): the indicator at the top of the screen.
/// Keeps a >= 44 pt tap height and identifier "connection-status".
struct ConnectionIndicatorButton: View {
    let routes: [ConnectionRoute]
    var activeRoutes: Set<ConnectionRoute> = []
    let pcBrowsing: Bool
    let usbPeer: String?
    let wifiPC: String?
    var cableOnly = false
    var panePeers: [(ConnectionRoute, String)] = []
    let openPCConnection: () -> Void

    @State private var showingDetails = false
    @State private var openPCAfterDismiss = false

    private var glyph: ConnectionIndicator.Glyph {
        ConnectionIndicator.glyph(routes, active: activeRoutes, pcBrowsing: pcBrowsing, cableOnly: cableOnly)
    }

    private var label: String {
        ConnectionIndicator.label(routes, active: activeRoutes, usbPeer: usbPeer, wifiPC: wifiPC,
                                  pcBrowsing: pcBrowsing, cableOnly: cableOnly)
    }

    var body: some View {
        Button { showingDetails = true } label: {
            ConnectionGlyphView(glyph: glyph)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(label)
        .accessibilityHint("Shows the connection details")
        .accessibilityIdentifier("connection-status")
        .sheet(isPresented: $showingDetails, onDismiss: {
            // One sheet at a time: PC Connection opens once the details have closed.
            if openPCAfterDismiss { openPCAfterDismiss = false; openPCConnection() }
        }) {
            ConnectionDetailsSheet(glyph: glyph, label: label, cableOnly: cableOnly,
                                   details: ConnectionIndicator.details(routes, active: activeRoutes,
                                                                        usbPeer: usbPeer, wifiPC: wifiPC,
                                                                        pcBrowsing: pcBrowsing, panePeers: panePeers)) {
                openPCAfterDismiss = true
                showingDetails = false
            }
        }
    }
}

/// Build 76 (NX076-08) & Build 83 (section 4, rule 7): the actual device, route, access, and "In use now"
/// for each connected route. Only shows what is already known; starts no connection.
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
                        ConnectionGlyphView(glyph: glyph, side: details.count > 1 ? 36 : 44).accessibilityHidden(true)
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
                            ConnectionGlyphView(glyph: ConnectionIndicator.glyph(for: detail.route), side: 30,
                                                highlighted: detail.inUse && details.count > 1)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(detail.title).font(.body.weight(.semibold))
                                if detail.inUse && details.count > 1 {
                                    Text("In use now")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Seaglass.green)
                                }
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

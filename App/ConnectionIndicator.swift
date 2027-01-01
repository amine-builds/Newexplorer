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
    case usb, companionWiFi, away, smb, sftp

    static func < (lhs: ConnectionRoute, rhs: ConnectionRoute) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The short word for this route (VoiceOver and the diagnostics report; not shown beside the icon).
    var tag: String {
        switch self {
        case .usb: return "USB"
        case .companionWiFi: return "Wi-Fi"
        case .away: return "Away"
        case .smb: return "SMB"
        case .sftp: return "SFTP"
        }
    }

    /// The vector template asset name for this route.
    var asset: String {
        switch self {
        case .usb: return "conn-usb"
        case .companionWiFi: return "conn-wifi"
        case .away: return "conn-away"
        case .smb: return "conn-smb"
        case .sftp: return "conn-sftp"
        }
    }

    /// The words VoiceOver reads for this route.
    var spoken: String {
        switch self {
        case .usb: return "USB"
        case .companionWiFi: return "Wi-Fi through Companion"
        case .away: return "Away, from outside"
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
        case off, waiting, usb, wifi, browsing, away, smb, sftp
        case multi(routes: [ConnectionRoute], active: Set<ConnectionRoute>)

        /// Asset name for single-icon states; nil for `.multi` (which draws each route's `route.asset`).
        var asset: String? {
            switch self {
            case .off: return "conn-off"
            case .waiting: return "conn-wait"
            case .usb: return "conn-usb"
            case .wifi: return "conn-wifi"
            case .browsing: return "conn-browse"
            case .away: return "conn-away"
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
        case .away: return .away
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
            let current = route(companionLink: session.activeLink)
            if current == .usb && !usbConnected {
                return session.link == .wifi ? .companionWiFi : nil
            }
            return current
        default: return nil
        }
    }

    static func route(companionLink link: CompanionLink) -> ConnectionRoute {
        switch link {
        case .usb: return .usb
        case .wifi: return .companionWiFi
        case .away: return .away
        }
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
    /// Build 85: `wantsWiFi`, Wi-Fi was chosen by hand while the cable is in, so the next copy takes it. What still runs over the cable
    /// keeps its mark until it has ended.
    static func activeRoutes(routes: [ConnectionRoute], visiblePaneRoutes: [ConnectionRoute?],
                             transferRoutes: [ConnectionRoute] = [], pcBrowsing: Bool = false, wantsWiFi: Bool = false) -> Set<ConnectionRoute> {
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
            if wantsWiFi, connected.contains(.companionWiFi) {
                active.insert(.companionWiFi)
            } else if connected.contains(.usb) {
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
        titleSpace(barWidth: barWidth, routeCount: routeCount, working: working) >= titleWidth * minScale
    }

    /// Build 85: between the word and the sign, or what turns while the app works. The bar's gaps leave nothing beside a spacer.
    static let titleGap: CGFloat = 12

    /// What is left for the word: without the left button, the padding, the 3 fixed 44 pt buttons, the 4 gaps of 8 pt between them (+ the
    /// progress view when busy), the sign, and the space before it.
    static func titleSpace(barWidth: CGFloat, routeCount: Int, working: Bool) -> CGFloat {
        barWidth - (44 + 8 + 132 + 32 + (working ? 28 : 0) + pillWidth(routeCount: routeCount) + titleGap)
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

    /// Build 76 (NX076-08) & Build 83 (section 4, rule 7): which devices a connected route reaches.
    struct Detail: Equatable, Identifiable {
        let route: ConnectionRoute
        /// The devices this route reaches, each once.
        let peers: [String]
        /// True when this route is currently in use.
        let inUse: Bool
        var id: Int { route.rawValue }
    }

    /// The details for the routes that are up. `panePeers` holds the device each open pane reaches.
    static func details(_ routes: [ConnectionRoute], active: Set<ConnectionRoute> = [], usbPeer: String? = nil, wifiPC: String? = nil,
                        panePeers: [(ConnectionRoute, String)] = []) -> [Detail] {
        Array(Set(routes)).sorted().map { route in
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
            return Detail(route: route, peers: names, inUse: active.contains(route))
        }
    }

    // MARK: Build 85: the bubble under the sign

    /// What the bubble under the sign says: the device, then each way to it.
    struct Bubble: Equatable {
        let title: String
        var lines: [String]
        /// A way that was tapped didn't answer.
        var failed = false
    }

    /// `offline`: a saved PC and when it was here last, for when nothing is connected. `awayUntil`: until when each PC stays open that is in
    /// use from outside, by its name in `details`. `waiting`: a PC that the Wi-Fi link goes to after another PC's copy. `listed`: the PCs whose
    /// ways stand below as rows, so the words leave them out (Build 87).
    static func bubble(_ details: [Detail], trying: WaySwitch.Try? = nil, no: WaySwitch.No? = nil, waiting: WaySwitch.No? = nil, cableOnly: Bool = false, browsing: Bool = false,
                       offline: (name: String, seen: Date?)? = nil, awayUntil: [String: Date] = [:], listed: Set<String> = [], now: Date = Date()) -> Bubble {
        if let trying { return Bubble(title: WaySwitch.tryingTitle(trying), lines: WaySwitch.stays(trying).map { [$0 + " until it works."] } ?? []) }
        if let no { return Bubble(title: WaySwitch.noTitle(no.of), lines: [WaySwitch.underTitle(no)], failed: true) }
        if details.isEmpty {
            if cableOnly {
                return Bubble(title: "Cable in, PC Companion not linked", lines: ["Is NewExplorer Companion open on the PC? A charger alone can’t show that a PC is there."])
            }
            guard let offline else { return Bubble(title: "Not connected", lines: ["Your PCs are under My devices, at the top left."]) }
            return Bubble(title: "Not connected", lines: [offline.name + (offline.seen.map { ": last seen " + DeviceWords.time($0, now: now) + "." } ?? ": not seen yet.")])
        }
        // Each device once, with the way in use first.
        var names: [String] = [], ways: [String: [Detail]] = [:]
        for detail in details {
            for name in detail.peers.isEmpty ? ["Your PC"] : detail.peers {
                if ways[name] == nil { names.append(name) }
                ways[name, default: []].append(detail)
            }
        }
        func words(_ name: String) -> String {
            let all = ways[name] ?? []
            var parts = all.filter(\.inUse).map { short($0.route) + ", in use now." }
            parts += all.filter { !$0.inUse }.map { short($0.route) + ($0.route == .smb || $0.route == .sftp ? " is open." : " is ready.") }
            if let until = awayUntil[name], all.contains(where: { $0.route == .away }) { parts.append(until == Away.always ? "Open." : "Open until " + Away.time(until, now: now) + ".") }
            return parts.joined(separator: " ")
        }
        let others = names.filter { !listed.contains($0) }
        var bubble = names.count == 1 ? Bubble(title: names[0], lines: others.map(words))
            : Bubble(title: "Connected", lines: others.map { $0 + ": " + words($0) })
        if browsing { bubble.lines.append("The PC is browsing this iPhone now.") }
        if let waiting { bubble.lines.append(waiting.words) }
        return bubble
    }
    private static func short(_ route: ConnectionRoute) -> String { route == .usb ? "Cable" : route.tag }

    /// How a way stands out while it is tried and after it failed.
    enum Mark: Equatable { case trying, failed }

    /// The sign also shows the way that is being tried and the one that failed, though it isn't connected.
    static func marks(trying: WaySwitch.Try?, no: WaySwitch.No?) -> [ConnectionRoute: Mark] {
        if let trying { return [route(companionLink: trying.link): .trying] }
        if let no { return [route(companionLink: no.of.link): .failed] }
        return [:]
    }
}

/// Build 76 (NX076-08) & Build 83 (section 4): single glyph or multi-connection pill on a soft tint.
/// No badge, no number. Build 85: a way that is being tried blinks, one that didn't answer is red and shakes once.
struct ConnectionGlyphView: View {
    let glyph: ConnectionIndicator.Glyph
    var side: CGFloat = 36
    var marks: [ConnectionRoute: ConnectionIndicator.Mark] = [:]
    /// The last connection has just broken: the broken chain is red for a moment.
    var broke = false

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
        let one = marks.first?.value
        let color = one == .failed || (broke && glyph == .off) ? Seaglass.red : Self.color(glyph.tint)
        let strong = reduceTransparency || contrast == .increased
        let corner = side * 0.3

        switch glyph {
        case let .multi(routes, active):
            let g = ConnectionIndicator.multiSlotGeometry(count: routes.count, side: side)
            let innerCorner = max(corner - g.edge, 4)
            HStack(spacing: g.spacing) {
                ForEach(routes, id: \.self) { route in
                    let mark = marks[route], isOn = active.contains(route) || mark != nil
                    ZStack {
                        if isOn {
                            RoundedRectangle(cornerRadius: innerCorner, style: .continuous)
                                .fill(mark == .failed ? Seaglass.red : Seaglass.green)
                        }
                        Image(route.asset)
                            .renderingMode(.template)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: g.iconSize, height: g.iconSize)
                            .foregroundStyle(isOn ? Seaglass.onAccent : Seaglass.green)
                    }
                    .frame(width: g.slotWidth, height: g.slotHeight)
                    .modifier(MarkedWay(mark: mark))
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
                    .fill(color.opacity(strong ? 0.24 : 0.14))
                if contrast == .increased {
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
            .foregroundStyle(color)
            .modifier(MarkedWay(mark: one))
            .frame(width: side, height: side)
        }
    }
}

/// Blinks while a way is tried, shakes once when it didn't answer. With Reduce Motion, or with the animations off, nothing moves.
private struct MarkedWay: ViewModifier {
    let mark: ConnectionIndicator.Mark?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(Motion.key) private var motion = Motion.standard
    @State private var dim = false
    @State private var shakes: CGFloat = 0

    private var still: Bool { reduceMotion || motion == .disabled }

    func body(content: Content) -> some View {
        content
            .opacity(mark == .trying ? (still ? 0.6 : dim ? 0.35 : 1) : 1)
            .modifier(Shake(at: shakes))
            .onChange(of: mark, initial: true) { _, mark in
                if mark == .trying, !still {
                    withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) { dim = true }
                } else {
                    var plain = Transaction()
                    plain.disablesAnimations = true
                    withTransaction(plain) { dim = false }
                }
                if mark == .failed, !still { withAnimation(.linear(duration: 0.45)) { shakes += 1 } }
            }
    }

    private struct Shake: GeometryEffect {
        var animatableData: CGFloat
        init(at place: CGFloat) { animatableData = place }
        func effectValue(size: CGSize) -> ProjectionTransform {
            ProjectionTransform(CGAffineTransform(translationX: 3 * sin(animatableData * .pi * 6), y: 0))
        }
    }
}

/// Build 76 (NX076-08) & Build 83 (section 4): the sign at the top of the screen. Keeps a >= 44 pt tap height and identifier
/// "connection-status". Build 85: a tap opens no page any more, only a bubble. Build 87: it shows all ways to the PC, and a tap chooses one.
struct ConnectionIndicatorButton: View {
    let routes: [ConnectionRoute]
    var activeRoutes: Set<ConnectionRoute> = []
    let pcBrowsing: Bool
    let usbPeer: String?
    let wifiPC: String?
    var cableOnly = false
    var panePeers: [(ConnectionRoute, String)] = []
    /// Build 87: the PCs whose ways are shown, and which saved server is on which PC.
    var pcs: [PCRow] = []
    var servers = ServersOnPCs.Sorted()
    var offline: (name: String, seen: Date?)?
    /// Build 86: how long each PC that is in use from outside stays open, by its name.
    var awayUntil: [String: Date] = [:]

    @ObservedObject private var ways = WaySwitch.shared
    @ObservedObject private var outside = AwayOpening.shared
    @State private var showing = false

    private var marks: [ConnectionRoute: ConnectionIndicator.Mark] { ConnectionIndicator.marks(trying: ways.trying, no: ways.no) }
    private var shown: [ConnectionRoute] { Array(Set(routes).union(marks.keys)).sorted() }

    var body: some View {
        Button { showing = true } label: {
            ConnectionGlyphView(glyph: ConnectionIndicator.glyph(shown, active: activeRoutes, pcBrowsing: pcBrowsing, cableOnly: cableOnly),
                                marks: marks, broke: ways.broke)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(ConnectionIndicator.label(routes, active: activeRoutes, usbPeer: usbPeer, wifiPC: wifiPC, pcBrowsing: pcBrowsing,
                                                      cableOnly: cableOnly))
        .accessibilityHint("Shows the ways to your PC")
        .accessibilityIdentifier("connection-status")
        .popover(isPresented: $showing, arrowEdge: .top) {
            ConnectionBubbleView(bubble: bubble, pcs: lists, waits: ways.trying != nil || outside.opening != nil, choose: choose, open: open)
                .presentationCompactAdaptation(.popover)
        }
        .onChange(of: ways.switched) { _, _ in showing = false }
    }

    private var bubble: ConnectionIndicator.Bubble {
        ConnectionIndicator.bubble(ConnectionIndicator.details(routes, active: activeRoutes, usbPeer: usbPeer, wifiPC: wifiPC, panePeers: panePeers),
                                   trying: ways.trying, no: ways.no, waiting: ways.waiting, cableOnly: cableOnly, browsing: pcBrowsing, offline: offline, awayUntil: awayUntil, listed: Set(pcs.map(\.titleWithTag)))
    }

    /// While a way is tried, the words say it alone.
    private var lists: [ConnectionBubbleView.PC] {
        guard ways.trying == nil else { return [] }
        let inPanes = MyDevices.shared.serversInPanes(), onWiFi = WiFiStatus.shared.isOnWiFi
        return pcs.map { pc in .init(row: pc, ways: pc.ways(servers: pc.fingerprint.flatMap { servers.on[$0] } ?? [], open: inPanes, onWiFi: onWiFi)) }
    }

    /// Cable and Wi-Fi: the words in the bubble go on, and it closes when it has worked. Away asks for Face ID, and what goes wrong there stands
    /// on the page of the PC.
    private func choose(_ link: CompanionLink, _ row: PCRow) {
        guard let pc = row.fingerprint else { return }
        if link != .away {
            Task { await ways.choose(.init(pc: pc, link: link, otherStays: true)) }
            return
        }
        showing = false
        Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            if case .no = await outside.open(row) { MyDevices.shared.page = .init(id: row.id) }
        }
    }

    private func open(_ server: SavedServer, in pane: String) {
        showing = false
        MyDevices.shared.open(server.what, in: pane, afterBubble: true)
    }
}

/// A few words, as wide as they need, and as high as they are at that width. With very large text on a small screen they can be scrolled.
struct ConnectionBubbleView: View {
    struct PC: Identifiable { let row: PCRow; let ways: [PCRow.Way]; var id: String { row.id } }
    let bubble: ConnectionIndicator.Bubble
    /// Build 87: below the words, all ways to each PC.
    var pcs: [PC] = []
    var waits = false
    var choose: (CompanionLink, PCRow) -> Void = { _, _ in }
    var open: (SavedServer, String) -> Void = { _, _ in }

    var body: some View {
        ViewThatFits(in: .vertical) {
            words
            ScrollView { words }
        }
        .accessibilityElement(children: pcs.isEmpty ? .combine : .contain)
        .accessibilityIdentifier("connection-bubble")
    }

    private var words: some View {
        AsWideAsNeeded(from: pcs.isEmpty ? 180 : 250, to: 300) {
            VStack(alignment: .leading, spacing: 4) {
                Text(bubble.title).font(.headline).foregroundStyle(bubble.failed ? Seaglass.red : .primary)
                ForEach(bubble.lines, id: \.self) { Text($0).font(.subheadline).foregroundStyle(.secondary) }
                ForEach(pcs) { pc in
                    if pc.row.titleWithTag != bubble.title { Text(pc.row.titleWithTag).font(.subheadline.weight(.semibold)).padding(.top, 8) }
                    ForEach(pc.ways) { way($0, of: pc.row) }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder private func way(_ way: PCRow.Way, of row: PCRow) -> some View {
        switch way.what {
        case let .link(link):
            if way.canChoose {
                Button { choose(link, row) } label: { WayLine(way: way) }
                    .buttonStyle(.plain)
                    .disabled(waits)
                    .accessibilityIdentifier("way-" + link.rawValue)
            } else {
                WayLine(way: way).accessibilityElement(children: .combine).accessibilityIdentifier("way-" + link.rawValue)
            }
        case let .server(server):
            Menu { OpenInPane { open(server, $0) } } label: { WayLine(way: way) }
                .menuOrder(.fixed)
                .disabled(!way.canChoose)
                .accessibilityIdentifier("way-server")
        }
    }
}

/// Build 87: one way to a PC in the bubble. Green with a tick is the one in use, and a grey one isn't there now.
private struct WayLine: View {
    let way: PCRow.Way

    var body: some View {
        HStack(spacing: 12) {
            WayPicture(way: way.what).foregroundStyle(way.inUse ? Seaglass.green : way.canChoose ? Seaglass.accent : Color.secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(way.title).fontWeight(way.inUse ? .semibold : .regular).foregroundStyle(way.inUse || way.canChoose ? Color.primary : Color.secondary)
                Text(way.line).font(.footnote).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            if way.inUse { Image(systemName: "checkmark").foregroundStyle(Seaglass.green).accessibilityHidden(true) }
        }
        .opacity(way.inUse || way.canChoose ? 1 : 0.6)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// The picture of a way, as in the sign.
struct WayPicture: View {
    let way: PCRow.Way.What

    var body: some View {
        Group {
            if let asset { Image(asset).renderingMode(.template).resizable().scaledToFit() } else { Image(systemName: "globe") }
        }
        .frame(width: 28, height: 24)
        .accessibilityHidden(true)
    }

    /// A WebDAV server has none of its own.
    private var asset: String? {
        switch way {
        case let .link(link): return ConnectionIndicator.route(companionLink: link).asset
        case .server(.share): return ConnectionRoute.smb.asset
        case .server(.sftp): return ConnectionRoute.sftp.asset
        case .server(.webdav): return nil
        }
    }
}

/// Build 85: a bubble asks once how large its words would like to be, without a width. A frame with a largest width answers with that width and
/// with the height of the lines before they break, so the bubble was too low as soon as one did. This says the width first, and then the
/// height at that width.
struct AsWideAsNeeded: Layout {
    var least: CGFloat, most: CGFloat
    init(from least: CGFloat, to most: CGFloat) { (self.least, self.most) = (least, most) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let words = subviews.first else { return .zero }
        // Less room than the largest width: a narrow screen, or the bubble's own answer from before.
        let room = min(proposal.width.map { max($0, 1) } ?? most, most)
        let width = min(max(words.sizeThatFits(.unspecified).width.rounded(.up), least), room)
        return CGSize(width: width, height: words.sizeThatFits(ProposedViewSize(width: width, height: nil)).height.rounded(.up))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

import Combine
import SwiftUI
import UIKit

// Build 85, My devices: every PC that is saved in the app, whether it is here now and how, or when it was here last. A PC is known by
// its certificate, so a new address changes nothing. The pages are in MyDevicesPages.swift.

/// One PC in the list and on its page.
struct PCRow: Identifiable, Equatable {
    /// Nil: a PC on the cable that isn't saved here.
    var server: SavedWebDAVServer?
    /// Its certificate, 64 hex digits. Nil for one that was saved without.
    var fingerprint: String?
    var title: String
    /// "ID AB12", when two have the same name.
    var tag: String?
    var cable = false
    var wifi = false
    /// Wi-Fi was chosen by hand while the cable is in.
    var wantsWiFi = false
    var record: PCTrustRecord?
    var last = PCPages.Page()

    static let onlyCable = "cable"
    var id: String { fingerprint ?? server?.id ?? Self.onlyCable }
    var here: Bool { cable || wifi }
    var inUse: CompanionLink? { cable && !(wifi && wantsWiFi) ? .usb : wifi ? .wifi : nil }
    var trusted: Bool { record?.state == .trusted }
    /// Trusted, and nobody has pressed Disconnect.
    var open: Bool { trusted && record?.disconnected != true && record?.pcPaused != true }
    var symbol: String { last.details?.laptop == false ? "desktopcomputer" : "laptopcomputer" }
    var titleWithTag: String { tag.map { "\(title) · \($0)" } ?? title }

    /// "Cable, Wi-Fi ready", or when it was here last.
    func line(now: Date = Date()) -> String {
        if server == nil { return "Cable · not added yet" }
        let way: String
        switch (cable, wifi) {
        case (true, true): way = wantsWiFi ? "Wi-Fi, cable ready" : "Cable, Wi-Fi ready"
        case (true, false): way = "Cable"
        case (false, true): way = "Wi-Fi"
        case (false, false): way = ""
        }
        switch record?.state {
        case .pending?: return "Waits for Approve on the PC"
        case .trusted?:
            if record?.disconnected == true { return "Disconnected here" }
            if record?.pcPaused == true { return "Disconnected on the PC" }
            if here { return way }
            return last.seen.map { "Last seen " + DeviceWords.time($0, now: now) } ?? "Not seen yet"
        default: return here ? way + " · not trusted" : "Not trusted"
        }
    }
    /// "212 GB free", for one that is here.
    var free: String? { here && open ? last.details?.mainDrive.map { DeviceWords.size($0.free) + " free" } : nil }

    /// All of them. `cable`: the PC on the cable now. `link`: the saved PC that the Wi-Fi link goes to, while it is up. `panes`: the
    /// PCs that a pane has open over Wi-Fi.
    static func list(servers: [SavedWebDAVServer], records: [String: PCTrustRecord], cable: (fingerprint: String?, name: String)?, link: String?,
                     panes: Set<String>, pages: [String: PCPages.Page], wantsWiFi: (String?) -> Bool) -> [PCRow] {
        var rows: [PCRow] = []
        // An older Companion doesn't say on the cable which PC it is.
        let unnamed = cable.flatMap { one in
            one.fingerprint == nil ? CompanionPeer.trustedMatch(peerID: nil, pcName: one.name, trusted: servers.filter { server in
                fingerprint(of: server).flatMap { records[$0] }?.state == .trusted
            })?.id : nil
        }
        for server in servers where server.isCompanion {
            let fp = fingerprint(of: server)
            var row = PCRow(server: server, fingerprint: fp, title: server.title)
            row.cable = cable.map { CompanionPeer.same($0.fingerprint, pinned: fp) || (unnamed != nil && unnamed == server.id) } ?? false
            row.wifi = link == server.id || (fp.map(panes.contains) ?? false)
            row.wantsWiFi = wantsWiFi(fp)
            row.record = fp.flatMap { records[$0] }
            row.last = fp.flatMap { pages[$0] } ?? PCPages.Page()
            // The same PC, saved for two folders: one row.
            if let at = rows.firstIndex(where: { $0.fingerprint != nil && $0.fingerprint == fp }) {
                if row.wifi && !rows[at].wifi { rows[at] = row }
            } else { rows.append(row) }
        }
        if let cable, !rows.contains(where: \.cable) {
            rows.append(PCRow(server: nil, fingerprint: CompanionPeer.normalized(cable.fingerprint), title: cable.name, cable: true))
        }
        let names = rows.map(\.title)
        for i in rows.indices { rows[i].tag = NXShortID.tag(name: rows[i].title, id: rows[i].fingerprint ?? "", names: names) }
        return rows.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// The trusted PC that was here last, for the sign when nothing is connected.
    static func lastHere(_ rows: [PCRow]) -> (name: String, seen: Date?)? {
        rows.filter(\.open).max { ($0.last.seen ?? .distantPast) < ($1.last.seen ?? .distantPast) }.map { ($0.title, $0.last.seen) }
    }

    static func fingerprint(of server: SavedWebDAVServer) -> String? { CompanionPeer.normalized(server.pinnedCertSHA256) }
}

/// What is open of My devices, and what a pane is asked to open.
@MainActor
final class MyDevices: ObservableObject {
    struct Page: Identifiable, Equatable { let id: String; var sendsText = false }
    struct Opening: Equatable {
        enum What: Equatable { case pc(SavedWebDAVServer), cable, share(SavedShare), sftp(SavedSFTPServer), webdav(SavedWebDAVServer) }
        /// "A" or "B".
        let pane: String
        let what: What
    }
    static let shared = MyDevices()

    /// The panel at the left.
    @Published var panel = false
    @Published var page: Page?
    /// The pane with that label listens.
    let openings = PassthroughSubject<Opening, Never>()
    /// The PCs that a pane has open over Wi-Fi, by certificate. The main screen says it.
    var panes: () -> Set<String> = { [] }

    /// Closes the pages, then the pane opens it with its own questions (a password, for example).
    func open(_ what: Opening.What, in pane: String) {
        let hadPage = page != nil
        page = nil
        panel = false
        Task {
            // A page that is still going away would swallow the pane's own one.
            if hadPage { try? await Task.sleep(nanoseconds: 600_000_000) }
            openings.send(Opening(pane: pane, what: what))
        }
    }

    func rows(bridge: USBBridgeService = .shared) -> [PCRow] {
        var open = panes()
        // The link knows better than a folder that was opened a while ago.
        if case .failed = bridge.wifiLinkState, let server = SavedWebDAVServers.shared.all.first(where: { $0.id == USBSettings.shared.wifiLinkServerID }),
           let pc = PCRow.fingerprint(of: server) { open.remove(pc) }
        var link = bridge.wifiOutboundReady ? USBSettings.shared.wifiLinkServerID : nil
        #if DEBUG
        if let made = DebugScreens.hereInTest { link = made }
        #endif
        return PCRow.list(servers: SavedWebDAVServers.shared.all, records: TrustedPCs.shared.records,
                   cable: bridge.usbOutboundReady ? bridge.connectedPeer.map { ($0.fingerprint, $0.pcName) } : nil,
                   link: link,
                   panes: open, pages: PCPages.shared.pages, wantsWiFi: { ChosenWay.shared.wantsWiFi($0) })
    }

    /// Writes down who is here. Called when something about the connections changes, and every 15 seconds while the app is in front.
    func note() {
        for row in rows() where row.open {
            if let pc = row.fingerprint, let way = row.inUse { PCPages.shared.here(pc, way: way.rawValue) }
        }
    }
}

extension USBBridgeService {
    /// Does this way to this PC work? It makes a connection of its own and closes it again; nothing that runs is touched.
    func reaches(_ one: WaySwitch.Try) async -> Bool {
        if one.link == .usb { return await cableSession(to: one.pc).map { $0.disconnect(); return true } ?? false }
        guard WiFiStatus.shared.isOnWiFi, let server = wifiLinkCandidates.first(where: { PCRow.fingerprint(of: $0) == one.pc }),
              let auth = SavedWebDAVServers.shared.auth(for: server),
              let session = await Self.connectWithin(10, { try await PCRefinder.open(server, auth: auth) }) else { return false }
        session.disconnect()
        guard CompanionPeer.same(session.capabilities.peerID, pinned: one.pc) else { return false }
        // The link for the PC goes there too. The search may have given it a new address.
        if let now = wifiLinkCandidates.first(where: { PCRow.fingerprint(of: $0) == one.pc }), TrustedPCs.shared.allowsRoute(now) {
            USBSettings.shared.wifiLinkServerID = now.id
            USBSettings.shared.wifiLink = true
            refreshWiFiLink()
        }
        return true
    }

    /// A session over the cable, when the cable goes to the PC with this certificate. Nil otherwise.
    func cableSession(to pc: String?) async -> WebDAVSession? {
        guard usbOutboundReady, let pc, CompanionPeer.same(connectedPeer?.fingerprint, pinned: pc),
              let session = await Self.connectWithin(8, { try await self.makeUSBWebDAVSession() }) else { return nil }
        guard CompanionPeer.same(session.capabilities.peerID, pinned: pc) else { session.disconnect(); return nil }
        return session
    }

    /// For the details on a PC's page, over the way that is in use.
    func detailsSession(_ row: PCRow) async -> WebDAVSession? {
        if row.inUse == .usb { return await cableSession(to: row.fingerprint) }
        guard row.inUse == .wifi, let server = row.server, let auth = SavedWebDAVServers.shared.auth(for: server) else { return nil }
        return await Self.connectWithin(8) {
            try await WebDAVSession.connect(url: server.urlString, link: .wifi, auth: auth, pinnedCertSHA256: server.pinnedCertSHA256,
                                            displayName: server.title)
        }
    }

    /// "Connect" on the page of a PC that isn't here, or that was disconnected here.
    @discardableResult
    func connect(_ row: PCRow) async -> Bool {
        guard let server = row.server, let pc = row.fingerprint else { return false }
        if row.record?.disconnected == true { setTrustDisconnected(false, for: server) }
        reconcileUSB(settings: .shared)
        // A cable that is in needs no choice: it counts first.
        let way: CompanionLink = usbOutboundReady && CompanionPeer.same(connectedPeer?.fingerprint, pinned: pc) ? .usb : .wifi
        return await WaySwitch.shared.choose(.init(pc: pc, link: way))
    }
}

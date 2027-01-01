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
    /// The Wi-Fi link goes to it and is up. Otherwise only a pane has it open over Wi-Fi.
    var linked = false
    /// Build 86: a pane has it open from outside, and it answers.
    var away = false
    /// A pane has it open from outside, also when it doesn't answer now.
    var hasFolderOutside = false
    /// Wi-Fi was chosen by hand while the cable is in.
    var wantsWiFi = false
    /// Connect was pressed, and the Wi-Fi link is still at another PC (`LinkTurn`).
    var waits = false
    var record: PCTrustRecord?
    var last = PCPages.Page()

    static let onlyCable = "cable"
    var id: String { fingerprint ?? server?.id ?? Self.onlyCable }
    /// The cable and the link know by themselves that the PC is here. Of one that only a pane has open each answer says it.
    var saysItself: Bool { cable || linked }
    /// It can be reached now, on any way.
    var here: Bool { atHome || away }
    /// Over the cable or Wi-Fi.
    var atHome: Bool { cable || wifi }
    var inUse: CompanionLink? { cable && !(wifi && wantsWiFi) ? .usb : wifi ? .wifi : away ? .away : nil }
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
        case (false, false): way = away ? "Away" : ""
        }
        switch record?.state {
        case .pending?: return "Waits for Approve on the PC"
        case .trusted?:
            if record?.disconnected == true { return "Disconnected here" }
            if record?.pcPaused == true { return "Disconnected on the PC" }
            if here { return way }
            if waits { return "Waits for another PC's copy" }
            return last.seen.map { "Last seen " + DeviceWords.time($0, now: now) } ?? "Not seen yet"
        default: return here ? way + " · not trusted" : "Not trusted"
        }
    }
    /// "212 GB free", for one that is here. With its time when it isn't of now.
    var free: String? { here && open ? last.details?.mainDrive.map { DeviceWords.size($0.free) + " free" + detailsFrom() } : nil }
    /// " · today, 18:40", when the storage and the battery aren't of now. A PC whose page is open is asked every 30 seconds.
    func detailsFrom(now: Date = Date()) -> String {
        last.at.flatMap { here && now.timeIntervalSince($0) < 120 ? nil : " · " + DeviceWords.time($0, now: now) } ?? ""
    }
    /// The buttons and the words below them while the PC can't be reached at home (pictures 3 and 4). `shows`: open until then. `mayBeOpen`:
    /// closed when the PC was heard last, or its time is over. Somebody can have opened it since, so it can be tried, and the PC decides.
    /// `didntAnswer`: the last try had no answer. `turnedAway`: the PC doesn't let this iPhone in, so only Connect is left.
    enum Outside: Equatable {
        case nothing, shows(Date), mayBeOpen, didntAnswer, turnedAway
        /// The words of the button that opens it from outside.
        var button: String? {
            switch self {
            case .shows, .mayBeOpen: return AwayWords.open
            case .didntAnswer: return AwayWords.again
            case .nothing, .turnedAway: return nil
            }
        }
    }
    func outside(built: Bool = Away.isBuilt, now: Date = Date()) -> Outside {
        guard built, open, !here, server != nil, let away = record?.away, away.allowed else { return .nothing }
        if away.turnedAway != nil { return .turnedAway }
        guard record?.awayKey != nil, away.key != false else { return .nothing }
        if away.unanswered != nil { return .didntAnswer }
        return away.isOpen(now: now) ? away.until.map(Outside.shows) ?? .mayBeOpen : .mayBeOpen
    }

    /// Why the Wi-Fi link doesn't come about is said on the page. Not while Away is open and the PC isn't at hand: then its way is Away, and
    /// "Check that both are on the same network" leads nowhere.
    func saysWhyNoWiFi(now: Date = Date()) -> Bool { open && !wifi && (atHome || record?.awayKey == nil || record?.away?.isOpen(now: now) != true) }

    /// Build 86: what the app says to this PC while it is at home, also when nobody opens My devices: how does your Away stand, or that Away
    /// was turned off on this iPhone outside.
    enum AwayCall: Equatable { case ask, tellOff }
    func awayCall(built: Bool = Away.isBuilt) -> AwayCall? {
        guard built, atHome, open else { return nil }
        if record?.awayIsOff == true { return .tellOff }
        return record?.awayKey == nil ? nil : .ask
    }
    /// Connect is there for one that is away. One that has disconnected this iPhone itself is connected again there, and its page says so.
    var canConnect: Bool { !here && server != nil && trusted && (record?.pcPaused != true || record?.disconnected == true) }

    enum Ending: Equatable { case revoke, remove, nothing }
    /// What stands at the end of its page. Trust is ended first, also while the PC is away: the record stays until the PC was told.
    /// Only a PC that isn't trusted is removed, because with it goes everything that is needed to tell it something.
    var ending: Ending {
        if server == nil || record?.state == .pending { return .nothing }
        return trusted ? .revoke : .remove
    }
    /// The question before a PC is removed. Trust that was ended here, and the PC doesn't know it yet: then that is said.
    var removeWords: String {
        guard record?.state == .revokedHere, record?.cancelledRequest != true else { return "To add it again, scan its QR code." }
        return "\(title) hasn't been told yet that you revoked its trust. It can't reach this iPhone without the PIN, but this iPhone stays in its list. To have it told, keep it here until it is in reach. To add it again, scan its QR code."
    }

    /// Whether a copy that a PC runs with this iPhone belongs on this PC's page, where it can be cancelled. Of one that came with the PIN it
    /// isn't known which PC it is, also when only one is here now. It has its bar on the app's own screen, as every copy has.
    func has(copyOf pc: String?) -> Bool { here && pc != nil && CompanionPeer.same(pc, pinned: fingerprint) }

    /// All of them. `cable`: the PC on the cable now. `link`: the saved PC that the Wi-Fi link goes to, while it is up. `panes`: the
    /// PCs that a pane has open over Wi-Fi. `away`: from outside.
    static func list(servers: [SavedWebDAVServer], records: [String: PCTrustRecord], cable: (fingerprint: String?, name: String)?, link: String?,
                     panes: Set<String>, away: Set<String> = [], foldersOutside: Set<String> = [], pages: [String: PCPages.Page], waiting: String? = nil, wantsWiFi: (String?) -> Bool) -> [PCRow] {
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
            row.linked = link == server.id
            row.wifi = row.linked || (fp.map(panes.contains) ?? false)
            row.away = fp.map(away.contains) ?? false
            row.hasFolderOutside = fp.map { away.contains($0) || foldersOutside.contains($0) } ?? false
            row.wantsWiFi = wantsWiFi(fp)
            row.waits = waiting == server.id && !row.here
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

/// Build 85: the Wi-Fi link goes to one PC at a time, and everything a PC copies to or from this iPhone over Wi-Fi runs in it. So it doesn't
/// go to another PC before the copy of its own one has ended.
enum LinkTurn {
    /// `now` and `next` are certificates. `copies`: whose copies aren't over, nil for a PC that came with the PIN and isn't known.
    /// `ended`: this PC was revoked or disconnected here, so nothing keeps the link.
    static func waits(now: String?, next: String?, copies: [String?], ended: Bool) -> Bool {
        guard let now, let next, now != next, !ended else { return false }
        return copies.contains { $0 == nil || $0 == now }
    }

    /// The PC may not have the link any more: revoked on either side, declined, or disconnected here.
    static func isEnded(_ record: PCTrustRecord?) -> Bool {
        guard let record else { return false }
        return ([.revokedHere, .revoked, .declined] as [PCTrustState]).contains(record.state) || (record.state == .trusted && record.disconnected)
    }

    /// `cableStays`: this PC is connected over the cable meanwhile.
    static func words(busy: String?, cableStays: Bool = false) -> String {
        "\(busy ?? "Another PC") is copying to or from this iPhone, and the Wi-Fi link goes to one PC at a time. "
            + (cableStays ? "The cable stays in use until that copy has ended." : "This PC is connected as soon as that copy has ended.")
    }
}

/// What is open of My devices, and what a pane is asked to open.
@MainActor
final class MyDevices: ObservableObject {
    struct Page: Identifiable, Equatable { let id: String; var sendsText = false }
    struct Opening: Equatable {
        /// `away`: from outside; `AwayOpening` has the connection.
        /// `place`: one folder of a PC that has several (Build 87).
        enum What: Equatable { case pc(SavedWebDAVServer), place(SavedWebDAVServer, String), away(SavedWebDAVServer), cable, share(SavedShare), sftp(SavedSFTPServer), webdav(SavedWebDAVServer) }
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
    /// The same from outside, as long as the PC answers.
    var panesAway: () -> Set<String> = { [] }
    /// Also those that don't answer now.
    var foldersOutside: () -> Set<String> = { [] }
    /// Build 87: the saved servers that a pane has open, by `SavedServer.id`.
    var serversInPanes: () -> Set<String> = { [] }
    /// The panes on the screen that have a folder of this PC open, and the PC's own number of that folder's place.
    var foldersOf: (String) -> [(pane: String, folder: PCFolder)] = { _ in [] }

    /// Build 87: which saved server is on which PC of the list.
    func servers(_ rows: [PCRow]) -> ServersOnPCs.Sorted {
        ServersOnPCs.sort(SavedServer.all, pcs: rows.compactMap(\.known), answers: ServersOnPCs.shared.answers)
    }

    /// Closes the pages, then the pane opens it with its own questions (a password, for example). `afterBubble`: it was chosen in the bubble
    /// under the sign, which closes first too.
    func open(_ what: Opening.What, in pane: String, afterBubble: Bool = false) {
        let hadPage = page != nil || afterBubble
        page = nil
        panel = false
        Task {
            // A page that is still going away would swallow the pane's own one.
            if hadPage { try? await Task.sleep(nanoseconds: 600_000_000) }
            openings.send(Opening(pane: pane, what: what))
        }
    }

    /// "Open in pane A" and "Open in pane B" of a PC.
    func openFiles(of row: PCRow, place: String? = nil, in pane: String) {
        if row.inUse == .away { Task { await AwayOpening.shared.open(row, pane: pane, folder: place.map { PCFolder(place: $0) }) } }
        else if let server = row.server, let place { open(.place(server, place), in: pane) }
        else { open(row.server.map { .pc($0) } ?? .cable, in: pane) }
    }

    func rows(bridge: USBBridgeService = .shared) -> [PCRow] {
        var open = panes()
        // The link knows better than a folder that was opened a while ago.
        if case .failed = bridge.wifiLinkState, let server = SavedWebDAVServers.shared.all.first(where: { $0.id == bridge.linkedServerID }),
           let pc = PCRow.fingerprint(of: server) { open.remove(pc) }
        var link = bridge.wifiOutboundReady ? bridge.linkedServerID : nil
        #if DEBUG
        if let made = DebugScreens.hereInTest { link = made }
        #endif
        return PCRow.list(servers: SavedWebDAVServers.shared.all, records: TrustedPCs.shared.records,
                   cable: bridge.usbOutboundReady ? bridge.connectedPeer.map { ($0.fingerprint, $0.pcName) } : nil,
                   link: link,
                   panes: open, away: panesAway(), foldersOutside: foldersOutside(), pages: PCPages.shared.pages, waiting: bridge.linkWaitsFor, wantsWiFi: { ChosenWay.shared.wantsWiFi($0) })
    }

    /// The PCs that were open from outside at the last `note`.
    private var wereAway = Set<String>()

    /// Writes down who is here. Called when something about the connections changes, and every 15 seconds while the app is in front.
    func note() {
        // Build 86: nobody says it when Away's time is over, so the pages look again.
        let areAway = panesAway()
        if areAway != wereAway { wereAway = areAway; objectWillChange.send() }
        let all = rows()
        for row in all where row.here { WaySwitch.shared.isHere(row.fingerprint) }
        for row in all where row.open && row.saysItself {
            if let pc = row.fingerprint, let way = row.inUse { PCPages.shared.here(pc, way: way.rawValue) }
        }
    }

    /// Build 86: a PC has answered over Wi-Fi or from outside.
    func answered(_ pc: String?, over link: CompanionLink, isNews: Bool = true, trust: TrustedPCs? = nil, pages: PCPages? = nil) {
        guard let pc = CompanionPeer.normalized(pc) else { return }
        let trust = trust ?? .shared, pages = pages ?? .shared
        if link == .away { trust.answersAgain(pc) }
        if trust.records[pc]?.state == .trusted { pages.here(pc, way: link.rawValue) }
        if isNews { objectWillChange.send() }
    }

    /// Build 86: it hasn't, or its door has turned this iPhone away. Its folder stays open, and the next answer brings everything back.
    func isSilent(_ pc: String?, over link: CompanionLink, _ no: AwayWay.No = .noAnswer, trust: TrustedPCs? = nil) {
        guard let pc = CompanionPeer.normalized(pc) else { return }
        if link == .away { (trust ?? .shared).outside(no, of: pc) }
        objectWillChange.send()
    }
}

extension SavedServer {
    var what: MyDevices.Opening.What {
        switch self {
        case let .share(one): return .share(one)
        case let .sftp(one): return .sftp(one)
        case let .webdav(one): return .webdav(one)
        }
    }
}

extension Location {
    /// The folder that is open here, for a new way to the same place of the same PC. Else the first one.
    func folder(for session: WebDAVSession) -> String {
        guard case let .webdav(old, path) = self, CompanionPeer.same(old.capabilities.peerID, pinned: session.capabilities.peerID),
              (old.capabilities.placeID ?? PCPlace.shared) == (session.capabilities.placeID ?? PCPlace.shared),
              old.capabilities.rootID == nil || old.capabilities.rootID == session.capabilities.rootID,
              WebDAVSession.samePath(old.basePath, session.basePath) else { return "/" }
        return path
    }
}

extension USBBridgeService {
    /// Does this way to this PC work? It makes a connection of its own and closes it again; nothing that runs is touched.
    func reaches(_ one: WaySwitch.Try) async -> Bool {
        if one.link == .usb { return await cableSession(to: one.pc).map { $0.disconnect(); return true } ?? false }
        guard WiFiStatus.shared.isOnWiFi, let server = wifiLinkCandidates.first(where: { PCRow.fingerprint(of: $0) == one.pc }),
              let auth = SavedWebDAVServers.shared.auth(for: server),
              let session = await Self.connectWithin(UInt64(one.seconds ?? 10), { try await PCRefinder.open(server, auth: auth) }) else { return false }
        session.disconnect()
        return CompanionPeer.same(session.capabilities.peerID, pinned: one.pc)
    }

    /// Build 86: the PC has answered. The link goes there too, and only when it is up the PC is connected. The search may have given it a new
    /// address. `begins`: false only looks how it stands, for one that waits for another PC's copy. Nil then: the link isn't to go there any more.
    func getsReady(_ one: WaySwitch.Try, begins: Bool = true, within seconds: Double = 6) async -> WaySwitch.Ready? {
        guard one.link == .wifi else { return .yes(one.link) }
        guard let server = wifiLinkCandidates.first(where: { PCRow.fingerprint(of: $0) == one.pc }), TrustedPCs.shared.allowsRoute(server) else {
            return begins ? .no(WaySwitch.isNotReady) : nil
        }
        if begins {
            USBSettings.shared.wifiLinkServerID = server.id
            USBSettings.shared.wifiLink = true
            refreshAndHurryWiFiLink()
        } else if !USBSettings.shared.wifiLink || USBSettings.shared.wifiLinkServerID != server.id { return nil }
        return await BestWay.getsReady(one, within: seconds, hasCable: { self.hasOnCable(one.pc) }, cableAnswers: {
            guard let session = await self.cableSession(to: one.pc) else { return false }
            session.disconnect()
            return true
        }, isLinked: {
            guard self.wifiOutboundReady, let id = self.linkedServerID, let linked = self.wifiLinkCandidates.first(where: { $0.id == id }) else { return false }
            return PCRow.fingerprint(of: linked) == one.pc
        }, waits: { self.linkWaitsFor == server.id ? LinkTurn.words(busy: self.wifiLinkPCName, cableStays: one.otherStays && self.isThere(one.pc, over: .usb)) : nil }, no: {
            if case let .failed(words) = self.wifiLinkState { return words }
            return nil
        })
    }

    /// Build 86: this way to the PC is there now. While the Wi-Fi link goes to this PC, it knows that better than an open folder.
    func isThere(_ pc: String?, over link: CompanionLink) -> Bool {
        let row = MyDevices.shared.rows(bridge: self).first { CompanionPeer.same($0.fingerprint, pinned: pc) }
        if link == .usb { return row?.cable == true }
        let linked = wifiLinkActive ? linkedServerID.flatMap { id in wifiLinkCandidates.first { $0.id == id } } : nil
        if let linked, CompanionPeer.same(PCRow.fingerprint(of: linked), pinned: pc) { return wifiOutboundReady }
        return row?.wifi == true
    }

    /// The cable goes to the PC with this certificate.
    func hasOnCable(_ pc: String?) -> Bool { usbOutboundReady && BestWay.isCable(to: connectedPeer?.fingerprint, of: pc) }

    /// A session over the cable, when the cable goes to the PC with this certificate. Nil otherwise.
    func cableSession(to pc: String?) async -> WebDAVSession? { try? await cableFolder(of: pc, place: nil) }

    /// The same for one of its folders. Build 87: that the PC doesn't open this one is told, because then no other way helps.
    func cableFolder(of pc: String?, place: String?) async throws -> WebDAVSession? {
        guard hasOnCable(pc), let pc else { return nil }
        do {
            let session = try await Self.connected(within: 8) { try await self.makeUSBWebDAVSession(place: place) }
            guard CompanionPeer.same(session.capabilities.peerID, pinned: pc) else { session.disconnect(); return nil }
            return session
        } catch {
            if PCWords.isAboutAFolder(error) { throw error }
            return nil
        }
    }

    /// For the details on a PC's page, over the way that is in use.
    func detailsSession(_ row: PCRow) async -> WebDAVSession? {
        if row.inUse == .usb { return await cableSession(to: row.fingerprint) }
        if row.inUse == .away || row.inUse == nil && row.hasFolderOutside { return await outsideSession(row) }
        guard row.inUse == .wifi, let server = row.server else { return nil }
        return await wifiSession(server)
    }

    /// Only while Face ID holds, so nobody is asked. Nobody there: then the page says so. Build 86: also after that it goes on asking while a pane
    /// has the folder open, so the PC comes back by itself.
    private func outsideSession(_ row: PCRow) async -> WebDAVSession? {
        guard let server = row.server, AwayLock.shared.holds else { return nil }
        do { return try await AwayWay.open(server) } catch {
            guard !Task.isCancelled else { return nil }
            if let no = error as? AwayWay.Refused { MyDevices.shared.isSilent(row.fingerprint, over: .away, no.isSure ? no.no : .noAnswer) }
            else if PCAnswers.isNoAnswer(error) { MyDevices.shared.isSilent(row.fingerprint, over: .away) }
            return nil
        }
    }

    /// The PC with this certificate over Wi-Fi, also when the link goes to another one. Nil when it isn't here.
    func wifiSession(to pc: String) async -> WebDAVSession? {
        guard WiFiStatus.shared.isOnWiFi, let server = wifiLinkCandidates.first(where: { PCRow.fingerprint(of: $0) == pc }) else { return nil }
        return await wifiSession(server)
    }

    private func wifiSession(_ server: SavedWebDAVServer) async -> WebDAVSession? {
        guard let auth = SavedWebDAVServers.shared.auth(for: server) else { return nil }
        return await Self.connectWithin(8) {
            try await WebDAVSession.connect(url: server.urlString, link: .wifi, auth: auth, pinnedCertSHA256: server.pinnedCertSHA256,
                                            displayName: server.title)
        }
    }

    /// "Connect" on the page of a PC that isn't here, or that was disconnected here. Build 86: it finds the best way by itself (`BestWay`).
    /// From outside it opens the PC's folders in a pane, because nothing else holds that way.
    func connect(_ row: PCRow) async {
        guard let server = row.server, let pc = row.fingerprint, WaySwitch.shared.trying == nil, AwayOpening.shared.opening == nil else { return }
        AwayOpening.shared.seen()
        if row.record?.disconnected == true { setTrustDisconnected(false, for: server) }
        reconcileUSB(settings: .shared)
        // While it was disconnected, the row didn't know a way from outside.
        let now = MyDevices.shared.rows(bridge: self).first { $0.fingerprint == pc } ?? row
        let outside: @MainActor () async -> BestWay.AwayEnd = { await AwayOpening.shared.open(now) }
        await BestWay.connect(to: pc, with: WaySwitch.shared, cable: { self.hasOnCable(pc) }, onWiFi: { WiFiStatus.shared.isOnWiFi },
                              away: now.outside().button == nil ? nil : outside)
    }
}

// MARK: - Build 86: what the app and a PC say to each other about Away at home

/// While a PC is at home, the app asks it about every 20 seconds how its Away stands, also when nobody opens My devices. So the iPhone knows it
/// when somebody opens Away on the PC and leaves. An Away that was turned off here outside is told to the PC at the same time.
@MainActor
final class AwayNews {
    static let pause: UInt64 = 20_000_000_000
    /// While no PC is there to be asked. So the first question comes right after the PC has connected, and not up to 20 seconds later.
    static let untilOneIsHere: UInt64 = 2_000_000_000
    /// The connections that the questions go over, so that not each one needs a new one. They end with this object.
    private var lines: [String: (way: CompanionLink, session: WebDAVSession)] = [:]
    private var missed: [String: Int] = [:]

    /// One round through the PCs. Tests give their own calls.
    static func round(_ rows: [PCRow], ask: (PCRow) async -> Void, tellOff: (String) async -> Void) async {
        for row in rows {
            guard let pc = row.fingerprint, !Task.isCancelled else { continue }
            switch row.awayCall() {
            case .ask?: await ask(row)
            case .tellOff?: await tellOff(pc)
            case nil: break
            }
        }
    }

    /// True: there was somebody to ask or to tell.
    func look(_ bridge: USBBridgeService = .shared) async -> Bool {
        let rows = MyDevices.shared.rows(bridge: bridge)
        for (pc, line) in lines where !rows.contains(where: { $0.fingerprint == pc && $0.inUse == line.way && $0.open }) { drop(pc) }
        await Self.round(rows, ask: { await ask($0, bridge) }, tellOff: { await tellOff($0, bridge) })
        return rows.contains { $0.awayCall() != nil }
    }

    private func ask(_ row: PCRow, _ bridge: USBBridgeService) async {
        guard let pc = row.fingerprint, let way = row.inUse else { return }
        if lines[pc] == nil, let session = await bridge.detailsSession(row) { lines[pc] = (way, session) }
        guard let session = lines[pc]?.session else { return }
        do {
            if let details = try await session.deviceDetails() { TrustedPCs.shared.heard(details.away, of: pc) }
        } catch { drop(pc) }
    }

    /// A PC that doesn't take it, such as an older Companion, is asked again when the app comes to the front the next time.
    private func tellOff(_ pc: String, _ bridge: USBBridgeService) async {
        guard missed[pc, default: 0] < 3 else { return }
        await bridge.tellAwayIsOff(pc)
        if TrustedPCs.shared.records[pc]?.awayIsOff == true { missed[pc, default: 0] += 1 }
    }

    private func drop(_ pc: String) { lines.removeValue(forKey: pc)?.session.disconnect() }
}

// MARK: - Build 86: Away on the page of a PC

/// What went wrong when a PC was to be opened from outside, when neither the row nor its colour says it.
struct AwayProblem: Equatable {
    let pc: String, words: String
    /// The PC has turned this iPhone away. That is over as soon as it answers again.
    var isFromThePC = false

    /// Also while a pane still has this PC open from outside.
    func shows(on row: PCRow) -> Bool {
        pc == row.fingerprint && !row.atHome && (!isFromThePC || row.record?.away?.unanswered != nil || row.record?.away?.turnedAway != nil)
    }
}

/// "Open it away from home": Face ID, then the way in, then the PC's folders in a pane. Only after a tap.
@MainActor
final class AwayOpening: ObservableObject {
    static let shared = AwayOpening()
    /// The PC that is being opened, by certificate.
    @Published private(set) var opening: String?
    @Published private(set) var problem: AwayProblem?
    /// By the pane that they are for. `keeps`: the folder that is open there stays.
    private var sessions: [String: (session: WebDAVSession, folder: PCFolder?, keeps: Bool)] = [:]
    /// A try that went wrong: "Try again" opens the same folder in the same pane. `beside`: what this pane had open then.
    struct Try {
        var pane: String, folder: PCFolder?
        var beside: PCFolder? = nil
        /// The PC doesn't open this folder any more. So "Try again" on its page opens the PC.
        var isClosed = false
    }
    private var last: [String: Try] = [:]
    /// From the tap on, also while Face ID is asked. `opening` begins after the yes, for the words on the page.
    private var isBusy = false
    private let lock: AwayLock

    init(lock: AwayLock = .shared) { self.lock = lock }

    /// What is opened, and where. Without a `pane`: the one of the last try, or else each one that has a folder of this PC open, and that folder
    /// stays open (Build 87), or else pane A. No folder: the PC's first one.
    static func plan(pane: String?, folder: PCFolder?, open: [(pane: String, folder: PCFolder)], last: Try?) -> [(pane: String, folder: PCFolder?)] {
        if let pane { return [(pane, folder)] }
        let first = last?.pane ?? open.first?.pane ?? "A"
        var wanted = open.first { $0.pane == first }?.folder
        // Since the last try somebody can have opened another folder there. Then that one counts.
        if let last, last.beside == wanted { wanted = last.isClosed ? nil : last.folder ?? wanted }
        return [(first, wanted)] + open.filter { $0.pane != first }.map { ($0.pane, $0.folder) }
    }

    /// Build 86: with the words when it didn't work, for a pane that offers it itself.
    @discardableResult
    func open(_ row: PCRow, pane: String? = nil, folder: PCFolder? = nil) async -> BestWay.AwayEnd {
        guard !isBusy, let server = row.server, let pc = row.fingerprint else { return .stopped }
        isBusy = true
        defer { isBusy = false }
        let folders = MyDevices.shared.foldersOf(pc), plan = Self.plan(pane: pane, folder: folder, open: folders, last: last[pc])
        func beside(_ pane: String) -> PCFolder? { folders.first { $0.pane == pane }?.folder }
        last[pc] = Try(pane: plan[0].pane, folder: plan[0].folder, beside: beside(plan[0].pane))
        problem = nil
        let began = ProcessInfo.processInfo.systemUptime
        do {
            try await lock.open(byHand: true)
            opening = pc
            defer { opening = nil }
            var isOpen = false, closed: Error?
            for one in plan {
                do {
                    let session = try await AwayWay.open(server, place: one.folder?.asked)
                    try session.mustBe(one.folder, of: pc)
                    if !isOpen {
                        isOpen = true
                        NXStep.ended(.connect, at: .pc(.away), began: began)
                        last[pc] = nil
                        TrustedPCs.shared.answersAgain(pc)
                        // What the PC says now is newer than what it said at home.
                        if let details = try? await session.deviceDetails() {
                            PCPages.shared.took(details, of: pc)
                            TrustedPCs.shared.heard(details.away, of: pc)
                        }
                    }
                    sessions[one.pane] = (session, one.folder, pane == nil && one.folder != nil && one.folder == beside(one.pane))
                    MyDevices.shared.open(.away(server), in: one.pane)
                } catch {
                    // Build 87: the PC is there and doesn't open this folder any more. No other one takes its place, and the next pane has its turn.
                    if PCWords.isAboutAFolder(error) { closed = closed ?? error } else if !isOpen { throw error } else { break }
                }
            }
            guard let closed else { return .open }
            let words = NXProblem.text(closed, doing: .connect, at: .pc(.away))
            problem = AwayProblem(pc: pc, words: words)
            if isOpen { return .open }
            last[pc]?.isClosed = true
            return .no(words)
        } catch {
            let words = NXProblem.text(error, doing: .connect, at: .pc(.away))
            if let no = error as? AwayWay.Refused {
                TrustedPCs.shared.outside(no.isSure ? no.no : .noAnswer, of: pc)
                // The row says that it didn't answer, and that isn't the whole truth here.
                if no.no == .notLetIn, !no.isSure { problem = AwayProblem(pc: pc, words: words, isFromThePC: true) }
            } else if !NXProblem.isStop(error) { problem = AwayProblem(pc: pc, words: words) }
            return NXProblem.isStop(error) ? .stopped : .no(words)
        }
    }

    /// The pane takes its connection.
    func take(_ pane: String) -> (session: WebDAVSession, folder: PCFolder?, keeps: Bool)? { sessions.removeValue(forKey: pane) }
    func seen() { problem = nil }
}

extension PCRow {
    /// How the PC with this certificate can be opened from outside now.
    @MainActor static func outside(of pc: String?) -> Outside { MyDevices.shared.rows().first { pc != nil && $0.fingerprint == pc }?.outside() ?? .nothing }
}

/// The pane whose last folder was one of a PC that isn't here: why, and the way from outside. Build 87: it looks again when the network changes.
struct NotHereLine: View {
    @ObservedObject var pane: Pane
    let pc: String
    /// The one that was open here.
    let folder: PCFolder
    let label: String
    @ObservedObject private var bridge = USBBridgeService.shared

    var body: some View {
        if let info = pane.infoNow(onWiFi: WiFiStatus.shared.isOnWiFi) { Text(info).font(.footnote) }
        OpenOutsideButton(pc: pc, folder: folder, pane: label) { pane.info = $0 }
    }
}

/// Build 86: in a pane whose last folder was one of a PC that isn't here. Nothing, when Away isn't set up for it.
struct OpenOutsideButton: View {
    let pc: String
    let folder: PCFolder
    /// The name of the pane, "A" for example.
    let pane: String
    let didntWork: (String) -> Void
    @ObservedObject private var outside = AwayOpening.shared
    @ObservedObject private var trust = TrustedPCs.shared
    @ObservedObject private var devices = MyDevices.shared

    var body: some View {
        if outside.opening == pc {
            HStack {
                Text(AwayWords.connecting)
                Spacer()
                ProgressView()
            }
            .font(.footnote).foregroundStyle(.secondary)
        } else if let row = devices.rows().first(where: { $0.fingerprint == pc }), let words = row.outside().button {
            Button(words, systemImage: "globe") {
                Task { if case let .no(words) = await outside.open(row, pane: pane, folder: folder) { didntWork(words) } }
            }
            .disabled(outside.opening != nil)
            .accessibilityIdentifier("pane-away-open-" + pane)
        }
    }
}

extension USBBridgeService {
    /// Says the steps for the key to this PC, over the cable or the Wi-Fi at home, with this iPhone's own grant.
    func awayTalk(with pc: String) -> AwaySetUp.Talk {
        // Closed when nobody asks over it any more.
        final class Line { var session: WebDAVSession?; deinit { session?.disconnect() } }
        let line = Line()
        return { [weak self] step in
            if line.session == nil { line.session = await self?.homeSession(to: pc) }
            guard let session = line.session else {
                throw ExplorerError("This PC can’t be reached at home now. Connect the cable, or join its Wi-Fi.", why: .cantConnect)
            }
            do { return try await session.awayKey(step) } catch {
                session.disconnect()
                line.session = nil
                throw error
            }
        }
    }

    /// Never from outside.
    private func homeSession(to pc: String) async -> WebDAVSession? {
        if let cable = await cableSession(to: pc) { return cable }
        guard WiFiStatus.shared.isOnWiFi, let server = wifiLinkCandidates.first(where: { PCRow.fingerprint(of: $0) == pc }),
              let auth = SavedWebDAVServers.shared.auth(for: server),
              let session = await Self.connectWithin(8, {
                  try await WebDAVSession.connect(url: server.urlString, link: .wifi, auth: auth, pinnedCertSHA256: server.pinnedCertSHA256,
                                                  displayName: server.title)
              }) else { return nil }
        guard CompanionPeer.same(session.capabilities.peerID, pinned: pc) else { session.disconnect(); return nil }
        return session
    }

    /// "Turn off Away on this iPhone": the key goes at once. The PC is told now when it is here, and else at the next contact at home.
    func turnOffAway(_ pc: String) {
        let setUp = AwaySetUp.shared.cancel(pc)
        TrustedPCs.shared.turnOffAway(pc)
        Task {
            await setUp?.value
            await tellAwayIsOff(pc)
        }
    }
    /// Not while a new "Set up" runs: with its yes the PC takes the new key, and the old one is gone there too.
    func tellAwayIsOff(_ pc: String) async {
        guard !AwaySetUp.shared.isRunning(pc), TrustedPCs.shared.records[pc]?.awayIsOff == true, (try? await awayTalk(with: pc)(.turnOff)) != nil else { return }
        TrustedPCs.shared.awayOffWasTold(to: pc)
    }
}

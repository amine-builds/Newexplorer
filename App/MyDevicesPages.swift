import SwiftUI
import UIKit

// Build 85: the panel at the left, the page of a PC, Send text, and what PCs may see. They take the place of the sheet "PC Connection"
// and have everything that stood on it.

/// The round-cornered symbol of a device: blue when it is here, grey when it isn't.
private struct DeviceSign: View {
    let symbol: String
    let here: Bool
    var side: CGFloat = 40

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: side * 0.48))
            .foregroundStyle(here ? Seaglass.accent : Color.secondary)
            .frame(width: side, height: side)
            .background((here ? Seaglass.accent : Color.secondary).opacity(0.14), in: RoundedRectangle(cornerRadius: side * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct Dot: View {
    let on: Bool
    var body: some View {
        Circle().fill(on ? Seaglass.green : Color.secondary).frame(width: 8, height: 8).accessibilityHidden(true)
    }
}

/// The name on a line of its own, then the dot with the state, then what is free.
private struct DeviceLines: View {
    let title: String
    let line: String
    let on: Bool
    var more: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary).lineLimit(2)
            HStack(spacing: 6) {
                Dot(on: on)
                Text(line).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let more { Text(more).font(.subheadline).foregroundStyle(.secondary) }
        }
    }
}

// MARK: - The panel

/// Slides in from the left, over the panes. A tap beside it closes it.
struct MyDevicesHost: ViewModifier {
    @ObservedObject private var devices = MyDevices.shared
    @ObservedObject private var bridge = USBBridgeService.shared
    @ObservedObject private var ways = WaySwitch.shared
    @AppStorage(Motion.key) private var motion = Motion.standard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frontSince = ProcessInfo.processInfo.systemUptime
    let scenePhase: ScenePhase
    /// The PCs that a pane has open over Wi-Fi, and from outside.
    let panes: () -> Set<String>
    let panesAway: () -> Set<String>
    let foldersOutside: () -> Set<String>
    let serversInPanes: () -> Set<String>
    let foldersOf: (String) -> [(pane: String, folder: PCFolder)]
    /// A copy runs, so the app goes on behind.
    let copies: () -> Bool
    /// Brings the pane to the front that is going to open something.
    let show: (String) -> Void

    func body(content: Content) -> some View {
        content
            .modifier(SidePanel(isOpen: $devices.panel, animation: motion.spring(reduceMotion), slides: !reduceMotion && motion != .disabled) { MyDevicesPanel() })
            .fullScreenCover(item: $devices.page) { page in
                DevicePage(id: page.id, sendsText: page.sendsText).accentOnEveryPage()
            }
            .onAppear {
                devices.panes = panes
                devices.panesAway = panesAway
                devices.foldersOutside = foldersOutside
                devices.serversInPanes = serversInPanes
                devices.foldersOf = foldersOf
            }
            .onReceive(devices.openings) { show($0.pane) }
            .onChange(of: bridge.usbOutboundReady || bridge.wifiOutboundReady, initial: true) { was, ready in
                ways.look()
                devices.note()
                if was, !ready, scenePhase == .active, ProcessInfo.processInfo.systemUptime - frontSince > 10, bridge.isRunning || bridge.wifiLinkActive {
                    ways.lastOneBroke()
                }
            }
            // The next cable that comes in counts first again.
            .onChange(of: bridge.usbOutboundReady) { _, ready in
                if !ready { ChosenWay.shared.cableIsOut() }
                ways.look()
                devices.note()
            }
            .onChange(of: bridge.wifiOutboundReady) { _, _ in ways.look() }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { frontSince = ProcessInfo.processInfo.systemUptime }
                // Build 86: Face ID's own window makes the app only inactive.
                if phase == .active { AwayLock.shared.cameBack() } else if phase == .background { AwayLock.shared.wentBehind() }
            }
            .onChange(of: ways.switched) { _, _ in devices.note() }
            .sensoryFeedback(.error, trigger: ways.failures)
            .sensoryFeedback(.success, trigger: ways.switched)
            .task(id: scenePhase == .active) {
                while scenePhase == .active, !Task.isCancelled {
                    devices.note()
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                }
            }
            .task(id: scenePhase == .background) {
                let news = AwayNews()
                while !Task.isCancelled, scenePhase != .background || copies() {
                    let found = await news.look()
                    try? await Task.sleep(nanoseconds: found ? AwayNews.pause : AwayNews.untilOneIsHere)
                }
            }
    }
}

/// Slides something in from the left over a page. A tap beside it closes it.
///
/// Build 85: the panel leaves in two steps. First it slides out, and from that moment on it takes no taps. Only when it is out it is taken away.
///
/// The page behind it is never hidden from VoiceOver, for the reason in `placedPane`: when hidden things come back, SwiftUI can leave a button
/// that has only a picture without its place. It is in the list of what is there, and a finger on it doesn't find it. The panel is marked as
/// modal instead, so VoiceOver stays in it as long as it is there.
struct SidePanel<Panel: View>: ViewModifier {
    @Binding var isOpen: Bool
    var animation: Animation?
    var slides = true
    @ViewBuilder let panel: () -> Panel
    @State private var isThere = false
    @State private var isIn = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if isThere {
                    GeometryReader { area in
                        let width = min(max(area.size.width * 0.84, 280), 400)
                        ZStack(alignment: .leading) {
                            Color.black.opacity(isIn ? 0.32 : 0)
                                .ignoresSafeArea()
                                .contentShape(Rectangle())
                                .onTapGesture { isOpen = false }
                                .accessibilityHidden(true)
                            panel()
                                .frame(width: width)
                                .frame(maxHeight: .infinity)
                                .background(Seaglass.canvas.ignoresSafeArea())
                                .opacity(slides || isIn ? 1 : 0)
                                .offset(x: slides && !isIn ? -(width + area.safeAreaInsets.leading + 8) : 0)
                                .accessibilityElement(children: .contain)
                                .accessibilityAddTraits(.isModal)
                        }
                    }
                    .allowsHitTesting(isOpen)
                    .onAppear { slide(in: isOpen) }
                }
            }
            .onChange(of: isOpen, initial: true) { _, open in
                if !open { slide(in: false) } else if isThere { slide(in: true) } else { isThere = true }
            }
    }

    private func slide(in value: Bool) {
        guard isThere else { return }
        withAnimation(animation) { isIn = value } completion: {
            // Opened or closed again meanwhile: the other one's end counts.
            guard isOpen == value else { return }
            if !value { isThere = false }
            // VoiceOver begins again at the top: in the panel, or at the button that has opened it.
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }
}

struct MyDevicesPanel: View {
    @ObservedObject private var devices = MyDevices.shared
    @ObservedObject private var bridge = USBBridgeService.shared
    @ObservedObject private var settings = USBSettings.shared
    @ObservedObject private var trusted = TrustedPCs.shared
    @ObservedObject private var pages = PCPages.shared
    @ObservedObject private var servers = SavedWebDAVServers.shared
    // `devices.servers` reads them.
    @ObservedObject var shares = SavedShares.shared
    @ObservedObject var sftp = SavedSFTPServers.shared
    @ObservedObject private var onPCs = ServersOnPCs.shared
    @ObservedObject private var ways = WaySwitch.shared
    @State private var scanning = false
    @State private var scanned: CompanionPairingCode?
    @State private var adding = false
    @State private var problem: String?
    @State private var showsShared = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("My devices").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { devices.panel = false } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Close")
                .accessibilityIdentifier("devices-close")
            }
            .padding(.leading, 20)
            .padding(.trailing, 8)
            .padding(.top, 6)
            list
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("my-devices")
        .accessibilityAction(.escape) { devices.panel = false }
        .sheet(isPresented: $scanning, onDismiss: add) { CompanionQRScanSheet { code in scanned = code } }
        .sheet(isPresented: $showsShared) {
            NavigationStack {
                SharedPlacesPage().toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsShared = false } } }
            }
            .accentOnEveryPage()
        }
        // Each pairing is settled with its PC, as the page "PC Connection" did when it was opened. Then the free space of those that are here.
        .task {
            await bridge.syncTrust()
            for row in devices.rows() where row.here && row.open {
                guard !Task.isCancelled, let pc = row.fingerprint, let session = await bridge.detailsSession(row) else { continue }
                if let details = try? await session.deviceDetails() {
                    pages.took(details, of: pc)
                    TrustedPCs.shared.heard(details.away, of: pc)
                }
                session.disconnect()
            }
        }
    }

    private var list: some View {
        let rows = devices.rows(bridge: bridge)
        let here = rows.filter(\.here), away = rows.filter { !$0.here }
        return List {
            if !here.isEmpty { Section("Connected") { ForEach(here) { deviceRow($0) } } }
            if !away.isEmpty { Section("Offline") { ForEach(away) { deviceRow($0) } } }
            Section {
                Button { scanning = true } label: {
                    HStack {
                        Label("Add a PC", systemImage: "qrcode.viewfinder")
                        if adding { Spacer(); ProgressView() }
                    }
                }
                .disabled(adding)
                .accessibilityIdentifier("usb-wifi-link-scan")
                Button { showsShared = true } label: { Label("Cable, PIN and shared places", systemImage: "cable.connector") }
                    .accessibilityIdentifier("devices-shared")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let problem { Text(problem).foregroundStyle(Seaglass.red) }
                    if rows.isEmpty {
                        Text("Open NewExplorer Companion on the PC and scan the QR code in its Settings, under Pair over Wi-Fi.")
                    } else {
                        Text("This iPhone's ID: \(NXShortID.of(PhoneWiFiLinkIdentity.current().id))")
                    }
                }
            }
            otherServers(rows)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListHeaderHeight, 0)
    }

    private func deviceRow(_ row: PCRow) -> some View {
        Button { devices.page = .init(id: row.id) } label: {
            HStack(spacing: 12) {
                DeviceSign(symbol: row.symbol, here: row.here)
                DeviceLines(title: row.titleWithTag, line: row.line(), on: row.here && (row.open || row.server == nil), more: row.free)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Seaglass.faint)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("device-row")
        // The short menu.
        .contextMenu {
            OpenFilesOf(row: row)
            if row.open {
                if row.here {
                    if row.atHome { Button("Send text", systemImage: "doc.on.clipboard") { devices.page = .init(id: row.id, sendsText: true) } }
                    if let server = row.server {
                        Button("Disconnect", systemImage: "power") { bridge.setTrustDisconnected(true, for: server) }
                    }
                } else {
                    Button("Connect", systemImage: "power") { Task { await bridge.connect(row) } }
                }
            } else if row.record?.disconnected == true {
                Button("Connect", systemImage: "power") { Task { await bridge.connect(row) } }
            }
        }
    }

    // SMB, SFTP and other WebDAV servers. Nothing that is saved changes here. Build 87: one on a PC of the list stands on the page of that PC.
    @ViewBuilder private func otherServers(_ rows: [PCRow]) -> some View {
        let sorted = devices.servers(rows)
        if !sorted.others.isEmpty {
            Section("Other servers") {
                ForEach(sorted.others) { item in
                    server(item, beside: sorted.others, rows)
                    if let pc = sorted.asks[item.id], let row = rows.first(where: { $0.fingerprint == pc }) { IsThisPC(server: item, pc: pc, name: row.titleWithTag) }
                }
            }
        }
    }

    private func server(_ item: SavedServer, beside all: [SavedServer], _ rows: [PCRow]) -> some View {
        let pcs = rows.filter { $0.known != nil }
        return Menu {
            OpenInPane { devices.open(item.what, in: $0) }
            if !pcs.isEmpty {
                Menu("This is one of my PCs", systemImage: "laptopcomputer") {
                    ForEach(pcs) { row in Button(row.titleWithTag) { if let pc = row.fingerprint { onPCs.yes(item, pc) } } }
                }
            }
        } label: {
            HStack(spacing: 12) {
                DeviceSign(symbol: item.symbol, here: false)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.shortName).font(.body.weight(.semibold)).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.leading)
                    Text(item.line(beside: all)).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Seaglass.faint)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityIdentifier("other-server-row")
    }

    /// Saves the PC from its QR code. That alone doesn't trust it, so its page opens, where Trust this PC stands.
    private func add() {
        guard let code = scanned else { return }
        scanned = nil
        problem = nil
        adding = true
        NXDiagnostics.asOne { Task {
            defer { adding = false }
            do {
                let session = try await CompanionPairing.pair(code)
                session.disconnect()
                bridge.refreshWiFiLink()
                bridge.startTrustedLinkIfPossible()
                if let pc = CompanionPeer.normalized(code.fingerprint) { devices.page = .init(id: pc) }
            } catch {
                problem = NXProblem.text(error, doing: .pair, at: .pc(nil))
            }
        } }
    }
}

/// A pane listens for what is chosen for it on My devices.
struct HearsMyDevices: ViewModifier {
    let pane: String
    let opens: (MyDevices.Opening.What) -> Void
    func body(content: Content) -> some View {
        content.onReceive(MyDevices.shared.openings) { if $0.pane == pane { opens($0.what) } }
    }
}

/// "Open in pane A" and "Open in pane B".
struct OpenInPane: View {
    let open: (String) -> Void
    var body: some View {
        Button("Open in pane A", systemImage: "folder") { open("A") }.accessibilityIdentifier("usb-open-pane-a")
        Button("Open in pane B", systemImage: "folder") { open("B") }.accessibilityIdentifier("usb-open-pane-b")
    }
}

/// Build 87: before the panes the folders, when the PC opens more than one for this iPhone.
struct OpenFilesOf: View {
    let row: PCRow
    var body: some View {
        let places = PCPlace.toChoose(row.record?.places)
        if places.isEmpty { OpenInPane { MyDevices.shared.openFiles(of: row, in: $0) } }
        ForEach(places) { place in
            Menu(place.name, systemImage: "folder") { OpenInPane { MyDevices.shared.openFiles(of: row, place: place.id, in: $0) } }
        }
    }
}

/// Build 87: asked once about a saved server that may be one of the PCs in the list. Under its row, and in the pane that has it open.
struct IsThisPC: View {
    let server: SavedServer
    /// The PC's certificate.
    let pc: String
    let name: String

    var body: some View {
        HStack(spacing: 10) {
            Text("Is this \(name)?").font(.subheadline).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Yes") { ServersOnPCs.shared.yes(server, pc) }.accessibilityIdentifier("is-this-pc-yes")
            Button("No") { ServersOnPCs.shared.no(server, pc) }.accessibilityIdentifier("is-this-pc-no")
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .onPaleWords()
    }
}

/// The question in a pane. A view of its own, because it looks at all PCs and servers, and the pane doesn't.
struct PaneAsksForItsPC: View {
    @ObservedObject var pane: Pane
    @ObservedObject private var devices = MyDevices.shared
    @ObservedObject private var onPCs = ServersOnPCs.shared

    var body: some View {
        if let server = SavedServer.of(pane.location) {
            let rows = devices.rows()
            if case let .ask(pc) = ServersOnPCs.match(server, pcs: rows.compactMap(\.known), answer: onPCs.answers[server.id]),
               let row = rows.first(where: { $0.fingerprint == pc }) {
                IsThisPC(server: server, pc: pc, name: row.titleWithTag)
            }
        }
    }
}

/// Build 87: which PC an old favorite means, when more than one can have been at its address. Asked once.
struct AsksWhichPC: ViewModifier {
    @ObservedObject var pane: Pane

    func body(content: Content) -> some View {
        content.alert("Which PC is “\(pane.whichPC?.favorite.title ?? "")” on?", isPresented: Binding(get: { pane.whichPC != nil }, set: { if !$0 { pane.whichPC = nil } }),
                      presenting: pane.whichPC) { question in
            let rows = MyDevices.shared.rows()
            ForEach(question.pcs) { server in
                // Two PCs with the same name are told apart as in My devices.
                Button(rows.first { $0.fingerprint == PCRow.fingerprint(of: server) }?.titleWithTag ?? server.title) {
                    NXDiagnostics.asOne { Task { await pane.opens(question, on: server) } }
                }
                .accessibilityIdentifier("which-pc")
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text(PCWords.askWhich) }
    }
}

// MARK: - The page of a PC

/// The same page for a PC that is here and for one that isn't: then it is grey, with the last values and their time.
struct DevicePage: View {
    let id: String
    let sendsText: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var devices = MyDevices.shared
    @ObservedObject private var bridge = USBBridgeService.shared
    @ObservedObject private var settings = USBSettings.shared
    @ObservedObject private var trust = TrustedPCs.shared
    @ObservedObject private var pages = PCPages.shared
    @ObservedObject private var servers = SavedWebDAVServers.shared
    @ObservedObject private var onPCs = ServersOnPCs.shared
    @ObservedObject private var ways = WaySwitch.shared
    @ObservedObject private var texts = TextsFromPCs.shared
    @ObservedObject private var outside = AwayOpening.shared
    @ObservedObject private var setUp = AwaySetUp.shared

    private enum Answer { case none, came, older }
    @State private var answer = Answer.none
    @State private var problem: String?
    @State private var asking = false
    @State private var connecting = false
    @State private var asksToRevoke = false
    @State private var asksToRemove = false
    @State private var asksToTurnOff = false
    @State private var writes = false

    private var row: PCRow? { devices.rows(bridge: bridge).first { $0.id == id } }

    var body: some View {
        NavigationStack {
            Group {
                if let row { page(row) } else { Color.clear.onAppear { dismiss() } }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label("My devices", systemImage: "chevron.left").labelStyle(.titleAndIcon) }
                        .accessibilityIdentifier("device-back")
                }
            }
        }
        .accessibilityIdentifier("device-page")
        .onAppear { if sendsText { writes = true } }
        .task { await bridge.syncTrust() }
        .onDisappear {
            outside.seen()
            setUp.seen(id)
        }
    }

    private func page(_ row: PCRow) -> some View {
        List {
            Section { header(row) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 4, trailing: 4))
            if let pc = row.fingerprint, let item = texts.items[pc] {
                Section("Text from your PC") { TextFromPC(item: item) }
            }
            if !row.open { Section { trustState(row) } }
            Group {
                if row.outside() != .nothing || isOpening(row) {
                    Section { connectButton(row) } footer: { underConnect(row, "device-away-words") }
                } else if isMissing(row) {
                    // Build 85: the note stands under its row, not in it. The round corner of the row cut off a letter of its second line.
                    Section { buttons(row) } footer: { underConnect(row, "device-not-found") }
                } else if let problem = outside.problem, problem.shows(on: row) {
                    // A pane has it open from outside, and it couldn't be opened in the other one.
                    Section { buttons(row) } footer: { redWords(problem) }
                } else {
                    Section { buttons(row) }
                }
            }
            .listRowBackground(Color.clear).listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
            transfers(row)
            if row.server != nil { connection(row) }
            folders(row)
            details(row)
            if row.cable { update }
            if row.server != nil {
                Section("What this PC may see") {
                    // Build 87: each trusted PC has its own. What a PC with the PIN sees is the same for all of them.
                    if let pc = row.fingerprint, row.trusted, let share = trust.shares[pc] {
                        NavigationLink { PCSharePage(pc: pc, name: row.title) } label: { Label(PCSharePage.words(share), systemImage: "eye") }
                            .accessibilityIdentifier("device-shared")
                    } else {
                        NavigationLink { SharedPlacesPage() } label: { Label(SharedPlacesPage.words(settings), systemImage: "eye") }
                            .accessibilityIdentifier("device-shared")
                    }
                }
                Section { ending(row) }
            }
            if let problem { Section { Text(problem).foregroundStyle(Seaglass.red).font(.callout) } }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Seaglass.canvas.ignoresSafeArea())
        .sheet(isPresented: $writes) { TextsSheet(asked: row.id).accentOnEveryPage() }
        .task(id: "\(row.here) \(row.open) \(row.inUse?.rawValue ?? "") \(row.hasFolderOutside) \(scenePhase == .active)") { await keepAsking(row) }
    }

    /// Only what this PC copies.
    @ViewBuilder private func transfers(_ row: PCRow) -> some View {
        let one = bridge.pcTransfer.flatMap { row.has(copyOf: $0.pc) ? $0 : nil }
        let saves = bridge.pcSaves.filter { row.has(copyOf: $0.snapshot.pc) }
        if one != nil || !saves.isEmpty {
            Section("PC transfer") {
                if let one { USBPCTransferBar(snapshot: one) }
                ForEach(saves) { USBPCTransferBar(snapshot: $0.snapshot, save: $0) }
            }
        }
    }

    private func header(_ row: PCRow) -> some View {
        HStack(spacing: 14) {
            DeviceSign(symbol: row.symbol, here: row.here, side: 64)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.titleWithTag).font(.title2.weight(.bold)).fixedSize(horizontal: false, vertical: true)
                if let model = row.last.details?.modelWords { Text(model).font(.subheadline).foregroundStyle(.secondary) }
                HStack(spacing: 6) {
                    if isOpening(row) {
                        Circle().fill(Seaglass.accent).frame(width: 8, height: 8).accessibilityHidden(true)
                        Text(AwayWords.connecting).font(.subheadline.weight(.semibold)).foregroundStyle(Seaglass.accent)
                    } else {
                        Dot(on: row.here && row.open)
                        Text(stateWords(row)).font(.subheadline.weight(.semibold)).foregroundStyle(row.here && row.open ? Seaglass.green : .secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("device-header")
    }

    private func stateWords(_ row: PCRow) -> String {
        guard row.open, let way = row.inUse else { return row.line() }
        switch way {
        case .usb: return "Connected over the cable"
        case .wifi: return "Connected over Wi-Fi"
        case .away: return "Connected away from home"
        }
    }

    // MARK: Build 86: from outside

    private func isOpening(_ row: PCRow) -> Bool { outside.opening != nil && outside.opening == row.fingerprint }

    /// One button for every way: the cable, Wi-Fi at home, and Away with Face ID (`BestWay`).
    private func connectButton(_ row: PCRow) -> some View {
        let opens = isOpening(row)
        return Button { connect(row) } label: {
            BigButton(title: connecting || opens ? "Connecting…" : "Connect", symbol: opens ? nil : "power", filled: true)
        }
        .buttonStyle(.plain)
        .disabled(connecting || ways.trying != nil || outside.opening != nil)
        .accessibilityIdentifier("pc-trust-disconnect")
    }

    private func underConnect(_ row: PCRow, _ id: String) -> some View {
        let (words, isRed) = row.underConnect(isOpening: isOpening(row), ways: ways, problem: outside.problem, busy: bridge.wifiLinkPCName, onWiFi: WiFiStatus.shared.isOnWiFi)
        return Text(words).font(.footnote).foregroundStyle(isRed ? Seaglass.red : .secondary).padding(.top, 8).accessibilityIdentifier(id)
    }

    private func redWords(_ problem: AwayProblem) -> some View {
        Text(problem.words).font(.footnote).foregroundStyle(Seaglass.red).padding(.top, 8).accessibilityIdentifier("device-away-words")
    }

    // MARK: Open files, Send text, Disconnect, or Connect

    @ViewBuilder private func buttons(_ row: PCRow) -> some View {
        if row.here || row.server == nil {
            HStack(spacing: 10) {
                Menu { OpenFilesOf(row: row) } label: { BigButton(title: "Open files", symbol: "folder", filled: true) }
                    .menuOrder(.fixed)
                    .accessibilityIdentifier("device-open-files")
                if row.open, let server = row.server {
                    // From outside NewExplorer only looks and copies.
                    if row.atHome {
                        Button { writes = true } label: { BigButton(title: "Send text", symbol: "doc.on.clipboard") }
                            .accessibilityIdentifier("device-send-text")
                    }
                    Button { bridge.setTrustDisconnected(true, for: server) } label: { BigButton(title: "Disconnect", symbol: "power") }
                        .accessibilityIdentifier("pc-trust-disconnect")
                }
            }
            .buttonStyle(.plain)
        } else if row.canConnect {
            connectButton(row)
        }
    }

    /// Trusted, nobody has pressed Disconnect, and it isn't here.
    private func isMissing(_ row: PCRow) -> Bool { !row.here && row.server != nil && row.open }

    private func connect(_ row: PCRow) {
        connecting = true
        Task { await bridge.connect(row); connecting = false }
    }

    // MARK: Trust

    /// Everything about a PC that isn't trusted on both sides, or that was disconnected.
    @ViewBuilder private func trustState(_ row: PCRow) -> some View {
        if let server = row.server {
            if row.fingerprint == nil {
                Text("Add this PC again with its QR code to trust it.").font(.footnote).foregroundStyle(.secondary)
            } else {
                Text(caption(row, server))
                    .font(.footnote)
                    .foregroundStyle(row.record?.pcPaused == true ? Seaglass.orange : .secondary)
                    .accessibilityIdentifier("usb-wifi-link-status")
                if let code = trust.code(for: server) {
                    Text("\(code.prefix(3)) \(code.suffix(3))")
                        .font(.system(.title, design: .monospaced).weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Pairing code \(code.map(String.init).joined(separator: " "))")
                        .accessibilityIdentifier("pc-trust-code")
                }
                switch row.record?.state {
                case .trusted?:
                    if row.record?.disconnected == true && row.here {
                        Button("Connect") { bridge.setTrustDisconnected(false, for: server) }.accessibilityIdentifier("pc-trust-connect")
                    }
                case .pending?:
                    Button("Check again") { Task { await bridge.syncTrust() } }.accessibilityIdentifier("pc-trust-check")
                    Button(role: .destructive) { bridge.revokeTrust(server) } label: { Text("Cancel request").redWord() }
                        .accessibilityIdentifier("pc-trust-cancel")
                case .revokedHere? where row.record?.cancelledRequest != true:
                    EmptyView()
                default:
                    Button { ask(server) } label: {
                        HStack { Text("Trust this PC").fontWeight(.semibold); if asking { Spacer(); ProgressView() } }
                    }
                    .disabled(asking)
                    .accessibilityIdentifier("pc-trust-ask")
                }
            }
        } else {
            Text("This PC is on the cable. To trust it, and to reach it over Wi-Fi, close this page and tap Add a PC. The QR code is in NewExplorer Companion, in Settings under Pair over Wi-Fi.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func caption(_ row: PCRow, _ server: SavedWebDAVServer) -> String {
        PCTrustCaption.text(record: row.record, pcName: server.title, onWiFi: WiFiStatus.shared.isOnWiFi,
                            linkPC: bridge.wifiLinkActive && bridge.linkedServerID == server.id, linkState: bridge.inboundWiFiState)
    }

    private func ask(_ server: SavedWebDAVServer) {
        problem = nil
        asking = true
        NXDiagnostics.asOne { Task {
            defer { asking = false }
            do { try await bridge.requestTrust(server) } catch { problem = NXProblem.text(error, doing: .trust, at: .pc(nil)) }
        } }
    }

    // MARK: Connection

    private func connection(_ row: PCRow) -> some View {
        Section {
            way(.usb, row, state: row.cable ? "Ready" : "Not plugged in", canSwitch: row.cable)
            way(.wifi, row, state: wifiWords(row), canSwitch: row.atHome && WiFiStatus.shared.isOnWiFi)
            awayLine(row)
            if let pc = row.fingerprint {
                let inPanes = devices.serversInPanes()
                ForEach(devices.servers(devices.rows(bridge: bridge)).on[pc] ?? []) { server($0, pc: pc, isOpen: inPanes.contains($0.id)) }
            }
        } header: { Text("Connection") } footer: {
            if let trying = ways.trying, trying.pc == row.fingerprint, row.atHome { Text(WaySwitch.tryingWords(trying)) }
            else if let no = ways.no, no.of.pc == row.fingerprint, row.atHome { Text(no.words).foregroundStyle(Seaglass.red) }
            else if let waiting = ways.waiting, waiting.of.pc == row.fingerprint, row.atHome { Text(waiting.words) }
            else if let words = linkProblem(row) { Text(words).foregroundStyle(Seaglass.orange).accessibilityIdentifier("usb-wifi-link-status") }
            else if let state = row.fingerprint.flatMap({ setUp.state(of: $0) }) { setUpWords(state, row) }
        }
    }

    /// Build 87: a share or a server on this PC. It has its own password and opens its own folder.
    private func server(_ item: SavedServer, pc: String, isOpen: Bool) -> some View {
        Menu {
            OpenInPane { devices.open(item.what, in: $0) }
            Divider()
            Button("This isn’t on this PC", systemImage: "rectangle.portrait.and.arrow.right") { onPCs.no(item, pc) }
                .accessibilityIdentifier("device-server-apart")
        } label: {
            HStack(spacing: 12) {
                WayPicture(way: .server(item)).foregroundStyle(isOpen ? Seaglass.green : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.wayName).fontWeight(isOpen ? .semibold : .regular).foregroundStyle(Color.primary).multilineTextAlignment(.leading)
                    Text(isOpen ? "In use now" : "Saved, with its own password").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 4)
                if isOpen { Image(systemName: "checkmark").foregroundStyle(Seaglass.green).accessibilityHidden(true) }
                else { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Seaglass.faint).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityIdentifier("device-server")
    }

    private func awayLine(_ row: PCRow) -> some View {
        let state = row.fingerprint.flatMap { setUp.state(of: $0) }
        // Only at home, because the PC has to be asked there.
        let begins: (() -> Void)? = row.open && row.atHome ? {
            if let pc = row.fingerprint { setUp.begin(pc, talk: bridge.awayTalk(with: pc)) }
        } : nil
        // The word "Open" does the same as Connect, while the PC isn't here.
        let connects: (() -> Void)? = row.canConnect && !connecting && ways.trying == nil && outside.opening == nil ? { connect(row) } : nil
        return AwayLine(away: row.record?.away, hasKey: row.record?.awayKey != nil, inUse: row.inUse == .away, atHome: row.atHome,
                        waits: state?.isRunning == true, setUp: begins, connect: connects)
    }

    /// Below the rows, as on the drawing: what to do on the PC, and then what came of it.
    @ViewBuilder private func setUpWords(_ state: AwaySetUp.State, _ row: PCRow) -> some View {
        switch state {
        case .waiting, .saidYes:
            VStack(alignment: .leading, spacing: 6) {
                Text(state.words)
                Button("Cancel") { if let pc = row.fingerprint { setUp.cancel(pc) } }
                    .font(.body)
                    .frame(minHeight: 32)
                    .accessibilityIdentifier("device-away-cancel")
            }
        case .done: Text(state.words).foregroundStyle(Seaglass.green).accessibilityIdentifier("device-away-words")
        case .failed: Text(state.words).foregroundStyle(Seaglass.red).accessibilityIdentifier("device-away-words")
        }
    }

    private func wifiWords(_ row: PCRow) -> String {
        if row.wifi { return "Ready" }
        if !row.here, row.last.way == "wifi", let seen = row.last.seen { return "Worked last, " + DeviceWords.time(seen) }
        return WiFiStatus.shared.isOnWiFi ? "Not connected" : "This iPhone isn’t on Wi-Fi"
    }

    /// Why the Wi-Fi link to this PC doesn't come about, when the app knows it.
    private func linkProblem(_ row: PCRow) -> String? {
        guard row.saysWhyNoWiFi(), let server = row.server, bridge.linkedServerID == server.id, case let .failed(words) = bridge.wifiLinkState else { return nil }
        return words
    }

    private func way(_ link: CompanionLink, _ row: PCRow, state: String, canSwitch: Bool) -> some View {
        let used = row.inUse == link && row.open, isHere = link == .usb ? row.cable : row.wifi
        let tries = ways.trying.map { $0.pc == row.fingerprint && $0.link == link && ($0.otherStays || $0.otherWent) } ?? false
        return HStack(spacing: 12) {
            Image(link == .usb ? "conn-usb" : "conn-wifi").renderingMode(.template).resizable().scaledToFit().frame(width: 28, height: 24)
                .foregroundStyle(isHere && row.open ? Seaglass.green : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(link == .usb ? "Cable" : "Wi-Fi").fontWeight(used ? .semibold : .regular)
                Text(used ? "In use now" : state).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if used {
                Image(systemName: "checkmark").foregroundStyle(Seaglass.green).accessibilityHidden(true)
            } else if tries {
                ProgressView()
            } else if canSwitch, row.open, let pc = row.fingerprint {
                Button("Switch") { Task { await ways.choose(.init(pc: pc, link: link, otherStays: true)) } }
                    .buttonStyle(.borderless)
                    .disabled(ways.trying != nil)
                    .accessibilityLabel(link == .usb ? "Switch to the cable" : "Switch to Wi-Fi")
                    .accessibilityIdentifier("device-switch-" + link.rawValue)
            }
        }
    }

    // MARK: Build 87: the folders of the PC that are open for this iPhone

    @ViewBuilder private func folders(_ row: PCRow) -> some View {
        if row.trusted, let places = row.record?.places, PCPlace.areWorthShowing(places) {
            Section {
                ForEach(places) { place in
                    LabeledContent { Text(place.level.title).multilineTextAlignment(.trailing) } label: { Label(place.name, systemImage: "folder") }
                        .labelStyle(PlainSymbol())
                        .accessibilityIdentifier("device-place")
                }
                if places.isEmpty { Text("This PC opens no folder for this iPhone.").foregroundStyle(.secondary) }
            } header: { Text("Folders on this PC") } footer: { Text(PCWords.changeIt) }
        }
    }

    // MARK: Storage and details

    @ViewBuilder private func details(_ row: PCRow) -> some View {
        // An older Companion gives none, so what is known of this PC stays as old as it is.
        if row.here, row.open, answer == .older {
            Section { Text("Update NewExplorer Companion on this PC to see its storage and battery here.").font(.footnote).foregroundStyle(.secondary) }
        }
        if let details = row.last.details, row.trusted {
            let then = row.detailsFrom()
            if !details.drives.isEmpty {
                Section("Storage" + then) {
                    ForEach(details.drives) { drive in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(drive.title)
                            ProgressView(value: drive.used).tint(row.here ? Seaglass.accent : .secondary)
                            Text(DeviceWords.space(drive)).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            Section("Details" + then) {
                fact("Battery", details.battery?.words, "battery.75percent")
                fact("Memory", details.memoryGB.map { "\($0) GB" }, "memorychip")
                fact("Processor", details.processor, "cpu")
                fact("System", details.windowsWords, "macwindow")
                fact("Companion", details.companion, "rectangle.split.2x1")
            }
        }
    }

    @ViewBuilder private func fact(_ name: String, _ value: String?, _ symbol: String) -> some View {
        if let value {
            LabeledContent { Text(value).multilineTextAlignment(.trailing) } label: { Label(name, systemImage: symbol) }
                .labelStyle(PlainSymbol())
        }
    }

    /// On opening the page, and every 30 seconds while it can be seen. Never behind.
    private func keepAsking(_ row: PCRow) async {
        // Build 86: also one whose folder is open from outside and that doesn't answer now, so that it comes back by itself. Not one that said no.
        guard scenePhase == .active, row.here || row.hasFolderOutside && row.record?.away?.turnedAway == nil, row.open, let pc = row.fingerprint else { return }
        if row.atHome { await bridge.tellAwayIsOff(pc) }
        var session: WebDAVSession?, again = false
        defer { session?.disconnect() }
        while !Task.isCancelled {
            if session == nil { session = await bridge.detailsSession(row) }
            if let open = session {
                do {
                    if let details = try await open.deviceDetails() {
                        answer = .came
                        pages.took(details, of: pc)
                        TrustedPCs.shared.heard(details.away, of: pc)
                    } else { answer = .older }
                    again = false
                } catch {
                    open.disconnect()
                    session = nil
                    // Build 86: a line that breaks says little. A new one shows at once whether the PC is still there.
                    if !again { again = true; continue }
                }
            }
            try? await Task.sleep(nanoseconds: session == nil ? 10_000_000_000 : 30_000_000_000)
        }
    }

    // MARK: Update, Revoke trust, Remove

    @ViewBuilder private var update: some View {
        if bridge.pcCompanionUpdateAvailable, let bundled = CompanionBundle.bundled {
            Section {
                if bridge.peerCanSelfUpdate {
                    Button { Task { await bridge.updatePCCompanion() } } label: {
                        HStack {
                            Label("Update PC Companion from \(bridge.peerCompanionName ?? "") to \(bundled.buildName)", systemImage: "arrow.down.circle")
                            if bridge.companionUpdateBusy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(bridge.companionUpdateBusy)
                    .accessibilityIdentifier("usb-update-companion")
                } else {
                    Text("NewExplorer Companion \(bridge.peerCompanionVersion ?? "") on this PC is older than \(bundled.buildName). Replace it once with \(bundled.buildName) from GitHub; after that, NewExplorer updates it over USB.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        if let message = bridge.companionUpdateMessage {
            Section { Text(message).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("usb-update-companion-message") }
        }
    }

    @ViewBuilder private func ending(_ row: PCRow) -> some View {
        if let server = row.server {
            // Build 86: it works outside too, and without the PC.
            if let pc = row.fingerprint, row.trusted, row.record?.awayKey != nil {
                Button(role: .destructive) { asksToTurnOff = true } label: { Text(AwayWords.turnOff).redWord().frame(maxWidth: .infinity) }
                    .accessibilityIdentifier("device-away-off")
                    .confirmationDialog(AwayWords.turnOff + "?", isPresented: $asksToTurnOff, titleVisibility: .visible) {
                        Button(AwayWords.turnOffShort, role: .destructive) { bridge.turnOffAway(pc) }.accessibilityIdentifier("device-away-off-confirm")
                        Button("Cancel", role: .cancel) {}
                    } message: { Text(AwayWords.turnOffWords(server.title)) }
            }
            switch row.ending {
            case .revoke:
                Button(role: .destructive) { asksToRevoke = true } label: { Text("Revoke trust").redWord().frame(maxWidth: .infinity) }
                    .accessibilityIdentifier("pc-trust-revoke")
                    // At the button, because since iOS 26 a question points to the view it belongs to.
                    .confirmationDialog("Revoke trust for \(server.title)?", isPresented: $asksToRevoke, titleVisibility: .visible) {
                        Button("Revoke trust", role: .destructive) { bridge.revokeTrust(server) }.accessibilityIdentifier("pc-trust-revoke-confirm")
                        Button("Cancel", role: .cancel) {}
                    } message: { Text(revokeWords(server)) }
            case .remove:
                Button(role: .destructive) { asksToRemove = true } label: { Text("Remove this PC").redWord().frame(maxWidth: .infinity) }
                    .accessibilityIdentifier("pc-trust-forget")
                    .confirmationDialog("Remove \(server.title)?", isPresented: $asksToRemove, titleVisibility: .visible) {
                        Button("Remove", role: .destructive) { remove(server) }.accessibilityIdentifier("pc-trust-forget-confirm")
                        Button("Cancel", role: .cancel) {}
                    } message: { Text(row.removeWords) }
            case .nothing: EmptyView()
            }
        }
    }

    private func revokeWords(_ server: SavedWebDAVServer) -> String {
        var text = "\(server.title) can no longer reach this iPhone without the PIN, and the Wi-Fi link to it stops. The PC is told as soon as it can be reached."
        if bridge.holdsWakeToken { text += " A transfer is running now: if the PC is copying to or from this iPhone, it stops." }
        return text + " The PC's shared folder stays saved here until you remove the PC."
    }

    private func remove(_ server: SavedWebDAVServer) {
        trust.forget(server)
        bridge.leaveLink(to: server)
        servers.forget(server)
        pages.keep(Set(servers.all.compactMap(PCRow.fingerprint(of:))))
        dismiss()
    }
}

/// Build 86: the row Away. It looks at the clock each minute, so it says "Closed" by itself when the time is over.
private struct AwayLine: View {
    let away: PCAway?
    let hasKey: Bool
    let inUse: Bool
    let atHome: Bool
    /// "Set up" was tapped, and it isn't done yet.
    let waits: Bool
    /// Nil: not now.
    let setUp: (() -> Void)?
    /// For the word "Open". Nil: the PC is here, or it is being connected already.
    let connect: (() -> Void)?

    var body: some View {
        TimelineView(.everyMinute) { time in
            let row = AwayRow(away, hasKey: hasKey, inUse: inUse, now: time.date)
            let color: Color = waits ? .secondary : row.isGreen ? Seaglass.green : row == .unanswered ? Seaglass.red : .secondary
            HStack(spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "globe").frame(width: 28).foregroundStyle(color).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Away").fontWeight(inUse ? .semibold : .regular).foregroundStyle(row == .comes ? .secondary : .primary)
                        Text(waits ? AwayWords.waiting : row.words(atHome: atHome, now: time.date)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if !waits, !row.opens || connect == nil, let word = row.word { sign(word, color) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("device-away")
                if waits { ProgressView() }
                else if row.opens, let connect, let word = row.word {
                    Button(action: connect) { sign(word, color) }
                        .buttonStyle(.borderless)
                        .accessibilityHint("Connects to this PC")
                        .accessibilityIdentifier("device-away-open")
                }
                else if row == .notSetUp, let setUp {
                    Button(AwayWords.setUp, action: setUp)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .onPaleWords()
                        .accessibilityLabel("Set up Away")
                        .accessibilityIdentifier("device-away-set-up")
                }
            }
        }
    }

    private func sign(_ word: String, _ color: Color) -> some View {
        Text(word).font(.subheadline.weight(.semibold)).foregroundStyle(color)
            .fixedSize()
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(color.opacity(0.14), in: Capsule())
    }
}

/// A symbol in the colour of the words, as on the drawing.
private struct PlainSymbol: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.icon.foregroundStyle(.primary).frame(width: 28).accessibilityHidden(true)
            configuration.title.foregroundStyle(.primary)
        }
    }
}

/// The three buttons below the name.
private struct BigButton: View {
    let title: String
    /// Nil: it is busy.
    let symbol: String?
    var filled = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.title3) } else { ProgressView().tint(filled ? Seaglass.onAccent : Seaglass.accent) }
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .foregroundStyle(filled ? Seaglass.onAccent : Seaglass.accent)
        .frame(maxWidth: .infinity, minHeight: 62)
        .padding(.horizontal, 4)
        .background(filled ? Seaglass.accent : Seaglass.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .opacity(isEnabled ? 1 : 0.5)
        .contentShape(Rectangle())
    }
}

// MARK: - Text

/// "Text from your PC", with Copy.
struct TextFromPC: View {
    let item: TextsFromPCs.Item

    var body: some View {
        HStack(spacing: 12) {
            Text(String(item.text.prefix(300))).lineLimit(3).font(.callout)
            Spacer(minLength: 4)
            Button("Copy") {
                UIPasteboard.general.string = item.text
                TextsFromPCs.shared.taken(item.id)
            }
            .buttonStyle(.bordered)
            .onPaleWords()
            .accessibilityIdentifier("text-from-pc-copy")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("text-from-pc")
    }
}

/// The same as a bar on the main screen, where the person is when the PC sends something.
struct TextFromPCBar: View {
    @ObservedObject private var texts = TextsFromPCs.shared

    var body: some View {
        if let item = texts.items.values.max(by: { $0.at < $1.at }) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("Text from your PC", systemImage: "doc.on.clipboard").font(.caption.weight(.semibold))
                    Spacer()
                    Button { texts.taken(item.id) } label: { Image(systemName: "xmark").frame(minWidth: 32, minHeight: 28).contentShape(Rectangle()) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Close")
                }
                TextFromPC(item: item)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .seaglassSurface()
        }
    }
}

/// Build 87: the symbol in the top bar, with a dot while a text has come that nobody has seen.
struct TextsButton: View {
    @ObservedObject private var texts = TextsFromPCs.shared
    @State private var shows = false

    var body: some View {
        Button { shows = true } label: {
            Image(systemName: "text.bubble")
                .overlay(alignment: .topTrailing) {
                    if texts.hasNews { Circle().fill(Seaglass.red).frame(width: 8, height: 8).offset(x: 4, y: -3) }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Texts")
        .accessibilityValue(texts.hasNews ? "A new one has come" : "")
        .accessibilityIdentifier("texts-button")
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(2)
        .sheet(isPresented: $shows) { TextsSheet().accentOnEveryPage() }
    }
}

/// Build 87: the texts of both directions, and a new one for a PC, typed or with Apple's own paste button. Nothing goes before a tap on Send.
/// From the top bar with one PC here: the symbol, Paste, Send.
struct TextsSheet: View {
    /// The row of the PC from whose page it was opened.
    var asked: String?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var bridge = USBBridgeService.shared
    @ObservedObject private var trust = TrustedPCs.shared
    @ObservedObject private var texts = TextsFromPCs.shared
    @State private var tapped: String?
    @State private var draft = TextDraft()
    @State private var problem: String?
    @State private var sent = 0
    @State private var open: Set<String> = []
    @FocusState private var writes: Bool

    /// The PCs that can take a text now. From outside none goes.
    private var here: [PCRow] { MyDevices.shared.rows(bridge: bridge).filter { $0.open && $0.atHome && $0.server != nil } }

    var body: some View {
        let here = here, chosen = TextTarget.chosen(tapped, asked: asked, here: here.map(\.id))
        let row = here.first { $0.id == chosen }
        NavigationStack {
            Form {
                Section {
                    if here.isEmpty || row == nil && asked != nil {
                        Text("Your PC isn’t here now. Texts go through the cable or your Wi-Fi at home.").font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("texts-nobody")
                    } else if here.count == 1 && row != nil || asked != nil {
                        Label("To \(row?.title ?? "")", systemImage: "desktopcomputer").accessibilityIdentifier("texts-to")
                    } else {
                        ForEach(here) { one in
                            Button { tapped = one.id } label: {
                                HStack {
                                    Label(one.title + (one.tag.map { " · " + $0 } ?? ""), systemImage: "desktopcomputer").foregroundStyle(.primary)
                                    Spacer()
                                    if one.id == chosen { Image(systemName: "checkmark").foregroundStyle(Seaglass.accent) }
                                }
                                .contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(one.id == chosen ? .isSelected : [])
                            .accessibilityIdentifier("texts-pc-\(one.id)")
                        }
                    }
                    TextField("Text or a link", text: Binding(get: { draft.text }, set: { write($0) }), axis: .vertical)
                        .lineLimit(3...12)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($writes)
                        .accessibilityIdentifier("send-text-field")
                        .disabled(draft.isOnItsWay)
                    HStack {
                        PasteButton(supportedContentTypes: [.utf8PlainText, .plainText, .url]) { providers in
                            Task { @MainActor in if let pasted = await Self.words(of: providers) { write(pasted) } }
                        }
                        Spacer()
                        if draft.isOnItsWay { ProgressView() } else {
                            Button { if let row { send(to: row) } } label: { Text("Send").onAccentWords() }
                                .buttonStyle(.borderedProminent)
                                .disabled(row == nil || PassedText.check(draft.text) == .empty)
                                .accessibilityIdentifier("send-text-send")
                        }
                    }
                } footer: {
                    if let problem { Text(problem).foregroundStyle(Seaglass.red).font(.callout) }
                    else if !here.isEmpty, row == nil, asked == nil { Text("Choose the PC that gets it.") }
                }
                if !texts.list.isEmpty {
                    Section {
                        ForEach(texts.list) { line($0) }
                    } header: {
                        HStack {
                            Text("Last texts")
                            Spacer()
                            Button("Clear") { texts.clear() }.font(.footnote).accessibilityIdentifier("texts-clear")
                        }
                    } footer: {
                        Text("The last ten in each direction stay for one hour, only in memory.")
                    }
                }
            }
            .navigationTitle("Texts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("texts-done") } }
        }
        .presentationDetents([.medium, .large])
        .sensoryFeedback(.success, trigger: sent)
        // What is on the page was seen, also one that comes while it is open.
        .onAppear { texts.seen() }
        // Once chosen it stays chosen, whoever comes and goes.
        .onChange(of: chosen, initial: true) { _, now in if tapped == nil, let now { tapped = now } }
        .onChange(of: texts.hasNews) { _, news in if news { texts.seen() } }
        .accessibilityIdentifier("texts-page")
    }

    private func name(_ pc: String) -> String {
        let name = trust.records[pc]?.name ?? ""
        return name.isEmpty ? "your PC" : name
    }

    private func line(_ item: TextsFromPCs.Item) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Label((item.isMine ? "To " : "From ") + name(item.pc), systemImage: item.isMine ? "arrow.up" : "arrow.down")
                    .font(.caption).foregroundStyle(.secondary)
                Text(String(item.text.prefix(open.contains(item.id) ? 5_000 : 300))).font(.callout).lineLimit(open.contains(item.id) ? nil : 3)
                Text(item.at, style: .time).font(.caption2).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture { if open.remove(item.id) == nil { open.insert(item.id) } }
            Spacer(minLength: 4)
            Button("Copy") {
                UIPasteboard.general.string = item.text
                texts.taken(item.id)
            }
            .buttonStyle(.bordered)
            .onPaleWords()
            .accessibilityIdentifier("texts-copy")
        }
        .accessibilityElement(children: .contain)
    }

    private func write(_ text: String) {
        if draft.write(text) { problem = nil }
    }

    private func send(to row: PCRow) {
        guard !draft.isOnItsWay else { return }
        if PassedText.check(draft.text) == .tooLong {
            problem = NXProblem.hint(PassedText.words(status: 413, error: nil, pc: row.title) ?? "", doing: .clipboard, at: .pc(row.inUse), why: .tooLarge)
            return
        }
        problem = nil
        draft.isOnItsWay = true
        let (words, number) = (draft.text, draft.number)
        NXDiagnostics.asOne { Task {
            defer { draft.isOnItsWay = false }
            let place = NXPlace.pc(row.inUse)
            guard let session = await USBBridgeService.shared.detailsSession(row) else {
                problem = NXProblem.hint("\(row.title) can’t be reached now. Try again.", doing: .clipboard, at: place, why: .cantConnect)
                return
            }
            defer { session.disconnect() }
            do {
                let (status, error) = try await session.sendText(words, number: number)
                guard let no = PassedText.words(status: status, error: error, pc: row.title) else {
                    NXStep.did(.clipboard, at: place)
                    if let pc = row.fingerprint { texts.sent(number, text: words, to: pc) }
                    sent += 1
                    dismiss()
                    return
                }
                problem = NXProblem.hint(no, doing: .clipboard, at: place, why: status == 403 ? .refused : nil)
            } catch {
                problem = NXProblem.text(error, doing: .clipboard, at: place)
            }
        } }
    }

    /// What Apple's button brings: a text, or the address of a link.
    @MainActor static func words(of providers: [NSItemProvider]) async -> String? {
        for provider in providers {
            if provider.canLoadObject(ofClass: NSString.self) {
                let words: String? = await withCheckedContinuation { found in
                    _ = provider.loadObject(ofClass: NSString.self) { value, _ in found.resume(returning: (value as? NSString).map { $0 as String }) }
                }
                if let words { return words }
            }
            if provider.canLoadObject(ofClass: NSURL.self) {
                let words: String? = await withCheckedContinuation { found in
                    _ = provider.loadObject(ofClass: NSURL.self) { value, _ in found.resume(returning: (value as? NSURL)?.absoluteString) }
                }
                if let words { return words }
            }
        }
        return nil
    }
}

// MARK: - What PCs may see, the cable and the PIN

/// Build 87: what one trusted PC may see of this iPhone, and what it may do there: one level for the whole PC, with the words of the PC's window.
struct PCSharePage: View {
    @ObservedObject private var trust = TrustedPCs.shared
    let pc: String
    let name: String

    /// "Photos and App files", and what it may do, when that isn't everything.
    static func words(_ share: PCShare) -> String {
        let places = SharedPlacesPage.words(share.names)
        return share.names.isEmpty || share.level == .all ? places : places + " · " + share.level.title
    }
    static func detail(_ level: PCLevel) -> String {
        switch level {
        case .nothing: return ""
        case .look: return "It changes nothing on this iPhone."
        case .add: return "It can send files and make folders. What is there already stays as it is."
        case .all: return "It can also rename, replace and delete."
        }
    }

    private func toggle(_ title: String, _ place: WritableKeyPath<PCShare, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { trust.shares[pc]?[keyPath: place] ?? false }, set: { on in change { $0[keyPath: place] = on } }))
    }
    private func change(_ how: (inout PCShare) -> Void) {
        guard var share = trust.shares[pc] else { return }
        how(&share)
        trust.setShare(share, of: pc)
    }

    var body: some View {
        List {
            Section {
                toggle("Photos & Albums", \.photos).accessibilityIdentifier("pc-share-photos")
                toggle("App files", \.appFiles).accessibilityIdentifier("pc-share-app")
                toggle("On My iPhone (granted folders)", \.onMyIPhone).accessibilityIdentifier("pc-share-iphone")
                toggle("iCloud Drive (granted folders)", \.iCloudDrive).accessibilityIdentifier("pc-share-icloud")
            } header: { Text("Places") } footer: {
                Text("Only for \(name). It also sees the folder that is open in a pane, unless its place is off here.")
            }
            Section {
                Picker("It may", selection: Binding(get: { trust.shares[pc]?.level ?? .look }, set: { level in change { $0.level = level } })) {
                    ForEach([PCLevel.look, .add, .all], id: \.self) { level in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(level.title)
                            Text(Self.detail(level)).font(.footnote).foregroundStyle(.secondary)
                        }
                        .tag(level)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .accessibilityIdentifier("pc-share-level")
            } header: { Text("It may") } footer: {
                Text("This counts over the cable and over Wi-Fi. Somebody who types the PIN on the PC gets what is set in Cable, PIN and shared places.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("What \(name) may see")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("pc-share-page")
    }
}

/// The same for every PC: which places of this iPhone they may see, how the cable starts, and the PIN for other programs.
struct SharedPlacesPage: View {
    @ObservedObject private var bridge = USBBridgeService.shared
    @ObservedObject private var settings = USBSettings.shared
    @State private var problem: String?
    @State private var copied = false

    /// "Photos, App files and 1 more".
    static func words(_ settings: USBSettings) -> String {
        words(PCShare(USBSharePolicy(sharePhotos: settings.sharePhotos, shareAppFiles: settings.shareAppFiles, shareOnMyIPhone: settings.shareOnMyIPhone,
                                     shareICloudDrive: settings.shareICloudDrive)).names)
    }
    static func words(_ places: [String]) -> String {
        switch places.count {
        case 0: return "Nothing"
        case 1, 2: return places.joined(separator: " and ")
        default: return places.prefix(2).joined(separator: ", ") + " and \(places.count - 2) more"
        }
    }

    var body: some View {
        List {
            Section {
                Toggle("Photos & Albums", isOn: $settings.sharePhotos)
                Toggle("App files", isOn: $settings.shareAppFiles)
                Toggle("On My iPhone (granted folders)", isOn: $settings.shareOnMyIPhone)
                Toggle("iCloud Drive (granted folders)", isOn: $settings.shareICloudDrive)
            } header: { Text("Places PCs may see with the PIN") } footer: {
                Text("A trusted PC has its own places, on its page in My devices. It starts with the ones that are on here. PCs come in through the USB cable, and over Wi-Fi only when they are trusted, through an encrypted connection this iPhone makes to them. Nothing listens on Wi-Fi. Keep NewExplorer open during transfers.")
            }
            Section {
                HStack(spacing: 12) {
                    let icon = USBBridgeStatusText.icon(usbConnected: bridge.usbLinkReady, wifiReady: bridge.wifiLinkReady)
                    Group {
                        if icon.hasPrefix("conn-") { Image(icon).renderingMode(.template).resizable().scaledToFit().frame(width: 28, height: 28) }
                        else { Image(systemName: icon).font(.title2) }
                    }
                    .foregroundStyle(bridge.usbLinkReady || bridge.wifiLinkReady ? Seaglass.green : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(USBBridgeStatusText.headline(usbPeer: bridge.usbLinkReady ? bridge.connectedPeer?.pcName : nil, usbOn: bridge.isRunning,
                                                          wifiOn: bridge.wifiLinkActive, wifiReady: bridge.wifiLinkReady, wifiPC: bridge.wifiLinkPCName)).font(.headline)
                        Text(status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                Toggle("Start USB automatically for trusted PCs", isOn: $settings.automaticUSB)
                    .accessibilityIdentifier("usb-automatic")
                    .onChange(of: settings.automaticUSB) { _, on in if on { bridge.startTrustedLinkIfPossible(settings: settings) } }
                if bridge.isRunning {
                    Button(role: .destructive) {
                        settings.automaticUSB = false
                        bridge.stop()
                    } label: { Text("Stop USB Cable Mode").redWord() }
                    .accessibilityIdentifier("usb-stop-button")
                } else {
                    Button { start() } label: { Text("Start USB Cable Mode").fontWeight(.semibold) }
                        .accessibilityIdentifier("usb-start-button")
                }
                if let problem = problem ?? bridge.lastError { Text(problem).foregroundStyle(Seaglass.red).font(.callout) }
            } header: { Text("Cable") }
            if bridge.isServing { pin }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Cable, PIN and shared places")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("shared-places-page")
    }

    private var pin: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pairing PIN").font(.caption).foregroundStyle(.secondary)
                    Text(bridge.formattedPin)
                        .font(.system(size: 30, weight: .bold, design: .monospaced))
                        .accessibilityIdentifier("usb-pairing-pin")
                }
                Spacer()
                Button {
                    UIPasteboard.general.string = bridge.pairingPin
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        copied = false
                    }
                } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                .buttonStyle(.bordered)
                .onPaleWords()
                Button { bridge.regeneratePin() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.bordered)
                    .onPaleWords()
                    .accessibilityLabel("Generate new PIN")
            }
            .padding(.vertical, 4)
            if bridge.pinRotatedAfterWrongTries {
                Label("Too many wrong PINs were tried, so iPhone made a new PIN.", systemImage: "exclamationmark.shield")
                    .font(.footnote)
                    .foregroundStyle(Seaglass.orange)
                    .accessibilityIdentifier("usb-pin-rotated-notice")
            }
        } header: { Text("PIN for other PC apps") } footer: {
            Text("A trusted PC needs no PIN. This PIN is only for a PC you don't trust, or for other PC apps such as WinSCP or rclone.")
        }
    }

    private var status: String {
        if (bridge.isRunning && (!bridge.isServing || !bridge.reverseReady)) || (bridge.wifiLinkActive && !bridge.isServing) { return "Reconnecting to Companion…" }
        if bridge.usbLinkReady { return "Wired USB-C active · Wi-Fi not required · Screen stays awake while copying" }
        if bridge.isRunning { return "Listening on USB (loopback only) · Screen stays awake while copying" }
        if bridge.wifiLinkActive { return "Wi-Fi only · USB is off · Screen stays awake while copying" }
        return "Connect your iPhone and Windows PC with a USB-C cable."
    }

    private func start() {
        problem = nil
        do { try bridge.start() } catch { problem = NXProblem.text(error, doing: .cable, at: .iphone) }
    }
}

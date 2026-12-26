#if DEBUG
import Network
import SwiftUI

// The pictures of every screen (UITests/ScreenTourTests.swift): this file and its hooks exist only in Debug builds, and
// the packaging step checks that the IPA has nothing of them. They do nothing unless the app starts with NX_SCREEN, a
// list such as "left=Long names;tabs=0;transfer". Then the app starts empty, with the files of
// Scripts/make_screen_files.py, and shows what the simulator can't reach (a connected PC, a share, a running transfer)
// in its real views with made-up values.
@MainActor
enum DebugScreens {
    /// The packaging step looks for this text in the app.
    nonisolated static let marker = "nx-debug-screens-only"

    nonisolated static let flags: [String: String] = {
        var found: [String: String] = [:]
        for part in (ProcessInfo.processInfo.environment["NX_SCREEN"] ?? "").split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            found[pair[0]] = pair.count == 2 ? pair[1] : ""
        }
        return found
    }()
    nonisolated static var on: Bool { !flags.isEmpty }
    nonisolated static func has(_ flag: String) -> Bool { flags[flag] != nil }
    nonisolated static func value(_ flag: String) -> String? { flags[flag] }
    nonisolated static func path(_ name: String) -> URL? {
        ProcessInfo.processInfo.environment[name].map { URL(fileURLWithPath: $0) }
    }

    /// Stands still until it is cancelled.
    nonisolated static func hold() async throws {
        while true { try await Task.sleep(nanoseconds: 200_000_000) }
    }

    // MARK: Before the first view

    /// The files that a screen test brings along: NX_FILES = {"name": "its bytes in base64", …}. They come into the hidden folder
    /// ".nx-made" in App files, which is empty at every such launch. A name with "/" at its end is a folder.
    private static func makeFiles() {
        guard let words = ProcessInfo.processInfo.environment["NX_FILES"],
              let files = try? JSONDecoder().decode([String: String].self, from: Data(words.utf8)) else { return }
        let fm = FileManager.default, folder = Location.documents.appendingPathComponent(".nx-made")
        try? fm.removeItem(at: folder)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, bytes) in files {
            let file = folder.appendingPathComponent(name)
            if name.hasSuffix("/") { try? fm.createDirectory(at: file, withIntermediateDirectories: true); continue }
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(base64Encoded: bytes)?.write(to: file)
        }
    }

    static func prepare() {
        makeFiles()
        guard on else { return }
        NSLog("%@", marker)
        let fm = FileManager.default
        if let domain = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: domain) }
        // Otherwise iOS asks about notifications over the pictures, once a transfer has run for 3 seconds.
        UserDefaults.standard.set(true, forKey: TransferNotifications.askedKey)
        let documents = Location.documents
        for name in (try? fm.contentsOfDirectory(atPath: documents.path)) ?? [] {
            let item = documents.appendingPathComponent(name)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: item.path)
            try? fm.removeItem(at: item)
        }
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for name in ["Background", "Diagnostics"] { try? fm.removeItem(at: support.appendingPathComponent(name)) }
        let files = path("NX_SCREEN_FILES")
        if let files, !has("empty") {
            for name in (try? fm.contentsOfDirectory(atPath: files.appendingPathComponent("Documents").path)) ?? [] {
                try? fm.copyItem(at: files.appendingPathComponent("Documents").appendingPathComponent(name),
                                 to: documents.appendingPathComponent(name))
            }
            // A folder that can't be opened, and one that can't be changed.
            let closed = documents.appendingPathComponent("Closed folder")
            try? fm.createDirectory(at: closed, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
            let fixed = documents.appendingPathComponent("Read-only folder with a long name")
            try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixed.path)
        }

        let defaults = UserDefaults.standard
        for (flag, label) in [("left", "A"), ("right", "B"), ("third", "extra.2")] {
            guard let folder = value(flag) else { continue }
            let spot: PaneSpot
            switch folder {
            case "place": spot = PaneSpot(kind: .place, place: Place.onMyIPhone.rawValue)
            case "photos": spot = PaneSpot(kind: .photos)
            default: spot = PaneSpot(kind: .appFiles, path: folder.split(separator: "/").map(String.init))
            }
            defaults.set(try? JSONEncoder().encode(spot), forKey: "savedFolder.\(label).spot")
        }
        if let tab = value("tabs") {
            defaults.set(true, forKey: "tabMode")
            defaults.set(Int(tab) ?? 0, forKey: "activeTab")
        }
        if has("third") {
            defaults.set([2], forKey: "extraTabs")
            defaults.set(2, forKey: "lastExtraTab")
        }
        if let columns = value("grid").flatMap(Int.init) {
            defaults.set(["A", "B"], forKey: "gridPanes")
            defaults.set(["A": columns, "B": columns], forKey: "gridColumns")
        }
        if has("servers") { saveServers() }
        if has("results") { saveResults() }
        switch value("background") {
        case "plain": AppBackground.shared.choice = .plain
        case let photo?:
            if let data = files.flatMap({ try? Data(contentsOf: $0.appendingPathComponent("Backgrounds/\(photo).jpg")) }) {
                AppBackground.shared.setPhoto(data)
            }
        case nil: break
        }
    }

    static let pcName = "Workshop PC with a long name"
    static let fingerprint = String(repeating: "4F9A27C1", count: 8)

    /// Two trusted PCs, one that isn't trusted, two shares, two SFTP servers and a WebDAV server.
    private static func saveServers() {
        let defaults = UserDefaults.standard
        let pins = [fingerprint, String(repeating: "8B03DE56", count: 8), String(repeating: "17A4C0F2", count: 8)]
        let names = [pcName, "Office laptop", "Living room"]
        var servers: [SavedWebDAVServer] = []
        for index in names.indices {
            servers.append(SavedWebDAVServer(urlString: "https://192.0.2.\(21 + index):8443", authKind: .token, username: "",
                                             displayName: names[index], pinnedCertSHA256: pins[index], isCompanion: true))
        }
        servers.append(SavedWebDAVServer(urlString: "https://files.example.com/shared/projects", authKind: .basic,
                                         username: "reader", displayName: "Shared projects on the file server"))
        defaults.set(try? JSONEncoder().encode(servers), forKey: SavedWebDAVServers.storeKey)
        let trusted = [PCTrustRecord(fingerprint: pins[0], name: names[0], pairingID: "", state: .trusted),
                       PCTrustRecord(fingerprint: pins[1], name: names[1], pairingID: "", state: .trusted, disconnected: true)]
        defaults.set(try? JSONEncoder().encode(trusted), forKey: TrustedPCs.listKey)
        let shares = [SavedShare(host: "192.0.2.21", share: "Workshop", user: "reader", name: "WORKSHOP"),
                      SavedShare(host: "storage.example.com", share: "Drawings and models of the workshop", user: "reader")]
        defaults.set(try? JSONEncoder().encode(shares), forKey: SavedShares.storeKey)
        let seal = "SHA256:u7Qk2vXw9cN4pR1tY6sB8dF3gH5jK0mL2nP4qS6uV8w"
        let sftp = [SavedSFTPServer(host: "printer.example.com", port: 22, user: "maker", authKind: .password,
                                    hostPublicKey: "", fingerprint: seal),
                    SavedSFTPServer(host: "backup.example.com", port: 2222, user: "archive", authKind: .privateKey,
                                    hostPublicKey: "", fingerprint: seal)]
        defaults.set(try? JSONEncoder().encode(sftp), forKey: SavedSFTPServers.storeKey)
    }

    /// The lists on the Logs page: tests in the settings, transfers in the diagnostic records.
    private static func saveResults() {
        let day = 86_400.0
        let tests = [
            NXBenchRecord(at: Date(timeIntervalSinceNow: -900), engine: .upload, workload: "optimize_batch", route: .usb,
                          setting: "4 MB pieces, 4 connections", rate: nil, note: "18% faster in 5 of 6 pairs, not applied"),
            NXBenchRecord(at: Date(timeIntervalSinceNow: -5_400), engine: .download, workload: "full_small", route: .wifi,
                          setting: "Build 75 default", rate: 61.4, note: "every file checked"),
            NXBenchRecord(at: Date(timeIntervalSinceNow: -day), engine: .upload, workload: "screen_one", route: .usb,
                          setting: "2 MB pieces, 2 connections", rate: nil, note: "Not counted: the iPhone was warm"),
        ]
        UserDefaults.standard.set(try? JSONEncoder().encode(tests), forKey: "nx.benchHistory.v1")
        let runs: [(NXTransferTiming.Kind, NXTransferTiming.Outcome, NXTransferTiming.Transport, Int64, Int64, [String])] = [
            (.toPC, .done, .usb, 4_280_000_000, 96_000, ["usb"]),
            (.toIPhone, .done, .wifi, 812_000_000, 14_200, ["usb", "wifi", "usb", "wifi"]),
            (.toPC, .failed, .wifi, 96_500_000, 41_000, ["wifi"]),
            (.local, .cancelled, .local, 18_000_000, 900, ["local"]),
        ]
        for run in runs {
            var facts = NXRunFacts.Facts()
            facts.engines = [run.0 == .toIPhone ? "phone_download_ranges" : "phone_upload_chunked"]
            facts.route = run.5
            facts.files = 12
            facts.peerBuild = 80
            facts.workload = "batch"
            NXDiagnostics.shared.timing(NXTransferTiming(kind: run.0, outcome: run.1, transport: run.2, prepMs: 420,
                                                         xferMs: run.4 - 900, finalMs: 480, totalMs: run.4, bytes: run.3,
                                                         waits: 0, thermalStart: 0, thermalEnd: 1, facts: facts),
                                        id: NXDiagnostics.newID())
        }
    }

    // MARK: What the hooks in the app ask for

    /// A page of the viewer that needs a server: a format that can't be played, a stream whose connection is lost, and
    /// a picture whose original can't be read.
    static func page(for entry: Entry) -> PageContent? {
        switch value("page") {
        case "unplayable":
            return .unplayable({
                throw ExplorerError("The connection to the server was lost before the whole file “\(entry.name)” was saved. Check the network and try again.")
            })
        case "lost":
            guard let nowhere = URL(string: "http://127.0.0.1:9/video.mp4") else { return nil }
            return .stream(nowhere, { throw ExplorerError("The connection to the server was lost.") })
        case "original":
            return .picture(ProgressivePicture(placeholder: nil, preview: { side in
                guard let url = path("NX_SCREEN_FILES")?.appendingPathComponent("Backgrounds/bright.jpg") else {
                    throw ExplorerError("There is no picture.")
                }
                return try await BoundedImage.decode(url: url, maxPixels: side)
            }, original: {
                throw ExplorerError("The connection to the server was lost before the whole picture was loaded. Check the network and try again.")
            }))
        default:
            return nil
        }
    }

    /// The questions about a server's key or certificate, which only a changed server asks.
    nonisolated static func certificate(for url: String) throws {
        guard let kind = value("certificate") else { return }
        let bytes = stride(from: 0, to: 64, by: 2).map { i in String(format: "%02X", (i * 37 + 19) % 256) }.joined(separator: ":")
        throw WebDAVCertificateChallenge(host: URL(string: url)?.host ?? "files.example.com", port: 8443, fingerprint: bytes,
                                         previousFingerprint: kind == "changed" ? "other" : nil)
    }
    nonisolated static func hostKey(host: String, port: Int) throws {
        guard let kind = value("hostkey") else { return }
        throw SFTPHostKeyChallenge(host: host, port: port, openSSHPublicKey: "ecdsa-sha2-nistp256 AAAA",
                                   algorithm: "ecdsa-sha2-nistp256",
                                   fingerprint: "SHA256:u7Qk2vXw9cN4pR1tY6sB8dF3gH5jK0mL2nP4qS6uV8w",
                                   isMismatch: kind == "changed")
    }

    /// The servers that the search on this Wi-Fi finds in a test: NX_FOUND = "Name=http://address:port;…". Works without
    /// NX_SCREEN, so the app keeps its files.
    nonisolated static let foundInTest: [(name: String, address: String)] = (ProcessInfo.processInfo.environment["NX_FOUND"] ?? "")
        .split(separator: ";").compactMap { part in
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            return pair.count == 2 ? (name: pair[0], address: pair[1]) : nil
        }
    /// Every one stands on the page for PCs and on the page for WebDAV servers.
    static var foundServers: [DiscoveredWebDAVServer]? {
        guard !foundInTest.isEmpty else { return nil }
        return [("_newexplorer._tcp", true), ("_webdav._tcp", false)].flatMap { type, isPC in
            foundInTest.map { server in
                DiscoveredWebDAVServer(id: type + "|" + server.name, name: server.name, serviceType: type, isCompanion: isPC,
                                       endpoint: .service(name: server.name, type: type, domain: "local.", interface: nil))
            }
        }
    }
    nonisolated static func address(of server: DiscoveredWebDAVServer) -> String? {
        foundInTest.first { $0.name == server.name }?.address
    }

    /// Devices the search on this Wi-Fi would find.
    static var devices: [FoundDevice]? {
        if !foundInTest.isEmpty {
            return foundInTest.map { FoundDevice(host: URL(string: $0.address)?.host ?? $0.address, name: $0.name, kind: "File sharing (port 445)") }
        }
        guard has("devices") else { return nil }
        return [FoundDevice(host: "192.0.2.21", name: "WORKSHOP", kind: "File sharing (port 445)"),
                FoundDevice(host: "192.0.2.34", name: "Network storage in the cellar", kind: "Mac or NAS (Bonjour)"),
                FoundDevice(host: "192.0.2.58", name: nil, kind: "File sharing (port 445)")]
    }

    /// A speed test of a share or a server: it stands still, or it is done at once.
    nonisolated static func smbSpeed(_ server: Share, bytes: Int64, compare: Bool,
                                     phase: @escaping @MainActor (String) -> Void) async throws -> Transfer.BenchmarkResult? {
        switch value("speed") {
        case "running":
            await phase("Uploading to Windows (\(server.backend.activeEngine.shortTitle))…")
            try await hold()
            return nil
        case "done":
            let passes = Transfer.BenchmarkReadSize.passes(compare: compare, smallFirst: true)
            let reads = passes.enumerated().map { Transfer.BenchmarkRead(size: $0.element, seconds: 0.36 + Double($0.offset) * 0.04) }
            return Transfer.BenchmarkResult(bytes: bytes, uploadSeconds: 0.71, reads: reads,
                                            diagnostics: "Write: 32 requests of 1 MiB, 21.4 ms on average, 48.9 ms at most\nRead: 32 requests of 1 MiB, 11.2 ms on average, 30.5 ms at most",
                                            engine: server.backend.activeEngine)
        default:
            return nil
        }
    }

    // MARK: Made-up values

    static let longName = "Drawing of the bracket for the workshop shelf, third version with rounded corners and longer slots (final).step"

    static func pcSnapshot(direction: String, state: String) -> USBPCTransferSnapshot? {
        USBPCTransferSnapshot(query: ["id": "screen-" + state, "started": "1", "name": longName, "index": "3", "count": "12",
                                      "bytes": "1480000000", "total": "3960000000", "speed": "41800000", "state": state,
                                      "direction": direction, "control": "1", "report": "1", "attempt": "1"])
    }

    /// A PC to test against. Its connection never opens, so a test that is started stands still.
    static func testTarget() -> NXTestTarget {
        var can = WebDAVCapabilities()
        can.isCompanion = true
        can.companionVersion = SettingsView.version
        can.maxStreams = 6
        can.supportsBench = true
        can.supportsRanges = true
        can.supportsRangeDownload = true
        can.supportsChunkedUpload = true
        can.peerID = fingerprint
        return NXTestTarget(name: pcName, peer: fingerprint, route: .usb, peerBuild: 80, version: SettingsView.version,
                            capabilities: can, connect: { try await hold(); throw CancellationError() })
    }
}
#endif

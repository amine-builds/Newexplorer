import CryptoKit
import XCTest
@testable import Newexplorer

/// Build 87, after the review: a place of this iPhone that is off for a PC is closed on every way that leads into it, and what runs there stops.
/// All of it with this iPhone's real server.
@MainActor
final class Build87EveryWayInTests: XCTestCase {
    /// One way to a folder. `lies`: the place in which the folder really lies. `through`: a place that this way goes through.
    private struct Way {
        let name: String, root: String, path: String, folder: URL
        let lies: WritableKeyPath<PCShare, Bool>
        var through: WritableKeyPath<PCShare, Bool>?
        var pane: FolderGrant?
        func isOpen(_ share: PCShare) -> Bool { share[keyPath: lies] && (through.map { share[keyPath: $0] } ?? true) }
    }
    private typealias Answer = (code: Int, text: String, json: [String: Any])
    private let pc = String(repeating: "C3", count: 32), key = "every-way-key-0123456789abcdefghijklmnopqrst"
    private let mark = "b87way" + String(UUID().uuidString.prefix(6)), closed = "This iPhone doesn’t open this place for this PC."
    private let settings = USBSettings.shared
    private var was = (false, false, false, false, false)
    private var base = URL(fileURLWithPath: "/"), bridge: USBBridgeService!, client: URLSession!
    private var ways: [Way] = [], inPanes: [USBPaneFolderSnapshot] = [], added: [(Entry, Place)] = []
    private var secret = ""

    private func begin() async throws {
        was = (settings.sharePhotos, settings.shareAppFiles, settings.shareOnMyIPhone, settings.shareICloudDrive, settings.wifiLink)
        settings.wifiLink = false
        base = try Files.workspace()
        let app = Location.documents.appendingPathComponent(mark), mine = base.appendingPathComponent(mark + "-mine")
        let drive = base.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs"), cloud = drive.appendingPathComponent(mark + "-cloud")
        let pickedCloud = drive.appendingPathComponent(mark + "-drive"), picked = base.appendingPathComponent(mark + "-picked")
        for folder in [app, mine, cloud, pickedCloud, picked] {
            try Files.fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("inside \(mark)".utf8).write(to: folder.appendingPathComponent("secret.txt"))
        }
        _ = await Places.shared.add([mine], to: .onMyIPhone)
        _ = await Places.shared.add([cloud], to: .iCloudDrive)
        func row(_ place: Place, _ folder: URL) async throws -> Entry {
            let rows = try await Places.shared.entries(for: place)
            let row = try XCTUnwrap(rows.first { $0.url?.lastPathComponent == folder.lastPathComponent }, place.title)
            added.append((row, place))
            return row
        }
        let mineRow = try await row(.onMyIPhone, mine), cloudRow = try await row(.iCloudDrive, cloud)
        ways = [
            Way(name: "App files", root: "app_files", path: "/" + mark, folder: app, lies: \.appFiles),
            Way(name: "App files through On My iPhone", root: "on_my_iphone", path: "/\(Places.appName)/\(mark)", folder: app, lies: \.appFiles, through: \.onMyIPhone),
            Way(name: "On My iPhone", root: "on_my_iphone", path: "/" + mineRow.name, folder: mine, lies: \.onMyIPhone),
            Way(name: "iCloud Drive", root: "icloud_drive", path: "/" + cloudRow.name, folder: cloud, lies: \.iCloudDrive),
        ]
        let panes: [(String, URL, Place?, WritableKeyPath<PCShare, Bool>)] = [
            ("a folder of App files", app, nil, \.appFiles),
            ("a folder of App files, opened in On My iPhone", app, .onMyIPhone, \.appFiles),
            ("a folder of On My iPhone", mine, .onMyIPhone, \.onMyIPhone),
            ("a folder of iCloud Drive", cloud, .iCloudDrive, \.iCloudDrive),
            ("a folder of iCloud Drive from the Files picker", pickedCloud, nil, \.iCloudDrive),
            ("a folder from the Files picker", picked, nil, \.onMyIPhone),
        ]
        for (name, folder, place, lies) in panes {
            for root in ["pane_a", "pane_b"] {
                ways.append(Way(name: root + ", " + name, root: root, path: "", folder: folder, lies: lies, pane: FolderGrant(folder, place: place, isPlaceRoot: false)))
            }
        }
        bridge = USBBridgeService(wakeLock: ScreenWakeLock(defaults: UserDefaults(suiteName: "B87-wake-" + UUID().uuidString)!, applyIdleTimer: { _ in }))
        bridge.registerPaneProvider { [weak self] in self?.inPanes ?? [] }
        try bridge.start(iphonePort: 0, reversePort: 0)
        client = URLSession(configuration: .ephemeral)
        secret = key
        TrustedPCKeys.shared.set(owned: [(key, pc)])
    }

    private func end() {
        client?.invalidateAndCancel()
        bridge?.stopAll()
        TrustedPCKeys.shared.set([])
        TrustedPCShares.shared.set([:])
        (settings.sharePhotos, settings.shareAppFiles, settings.shareOnMyIPhone, settings.shareICloudDrive, settings.wifiLink) = was
        for (row, place) in added { Places.shared.remove(row, from: place) }
        try? Files.fm.removeItem(at: Location.documents.appendingPathComponent(mark))
        try? Files.fm.removeItem(at: base)
    }

    private func share(_ app: Bool, _ mine: Bool, _ cloud: Bool, photos: Bool = false) -> PCShare {
        var share = PCShare()
        (share.photos, share.appFiles, share.onMyIPhone, share.iCloudDrive, share.level) = (photos, app, mine, cloud, .all)
        return share
    }
    private func show(_ way: Way) {
        inPanes = way.pane.map { [USBPaneFolderSnapshot(id: way.root, title: "Pane · " + way.folder.lastPathComponent, url: way.folder, grant: $0)] } ?? []
    }
    private static func coded(_ path: String) -> String { path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path }
    private func ask(_ method: String, _ path: String, _ body: String? = nil, sha: Bool = false) async throws -> Answer {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(bridge.iphonePort)\(path)")))
        request.httpMethod = method
        request.httpBody = body.map { Data($0.utf8) }
        request.setValue(secret, forHTTPHeaderField: "X-NX-Pin")
        if sha, let body { request.setValue(Self.digest(body), forHTTPHeaderField: USBUploadDigest.header); request.httpBody = nil }
        let (data, answer) = try await client.data(for: request)
        return (try XCTUnwrap(answer as? HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self),
                (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }
    private static func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func names(_ folder: URL) -> [String] { ((try? Files.fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    /// Every request that leads into this folder. True: it got through.
    private func tries(_ way: Way) async throws -> [(String, Bool)] {
        let root = "root=\(way.root)&path=", at = Self.coded(way.path), dav = "/dav/\(way.root)\(at)"
        func there(_ name: String) -> Bool { Files.fm.fileExists(atPath: way.folder.appendingPathComponent(name).path) }
        var out: [(String, Bool)] = []
        out.append(("list", try await ask("GET", "/_nx_usb/files/list?\(root)\(at)/").text.contains("secret.txt")))
        out.append(("search", try await ask("GET", "/_nx_usb/files/search?\(root)\(at)/&q=secret").text.contains("secret.txt")))
        out.append(("check", try await ask("GET", "/_nx_usb/files/check?\(root)\(at)/secret.txt&digest=1").json["sha256"] != nil))
        out.append(("download", try await ask("GET", "/_nx_usb/files/download?\(root)\(at)/secret.txt").text.contains(mark)))
        out.append(("size of a download", try await ask("HEAD", "/_nx_usb/files/download?\(root)\(at)/secret.txt").code == 200))
        out.append(("WebDAV list", try await ask("PROPFIND", dav + "/").text.contains("secret.txt")))
        out.append(("WebDAV download", try await ask("GET", dav + "/secret.txt").text.contains(mark)))
        _ = try await ask("PUT", "/_nx_usb/files/upload?\(root)\(at)/one.txt&overwrite=0", "new")
        out.append(("upload in one piece", there("one.txt")))
        let begun = try await ask("POST", "/_nx_usb/upload/init?\(root)\(at)/pieces.txt&size=3&overwrite=0")
        if let id = begun.json["id"] as? String {
            _ = try await ask("PUT", "/_nx_usb/upload/\(id)?offset=0", "new")
            _ = try await ask("POST", "/_nx_usb/upload/\(id)/commit", "new", sha: true)
        }
        out.append(("upload in pieces", there("pieces.txt")))
        _ = try await ask("PUT", dav + "/dav.txt", "new")
        out.append(("WebDAV upload", there("dav.txt")))
        _ = try await ask("POST", "/_nx_usb/files/mkdir?\(root)\(at)/folder")
        out.append(("new folder", there("folder")))
        _ = try await ask("MKCOL", dav + "/folder-dav")
        out.append(("WebDAV folder", there("folder-dav")))
        try Data("own".utf8).write(to: way.folder.appendingPathComponent("own.txt"))
        _ = try await ask("POST", "/_nx_usb/files/rename?root=\(way.root)&from=\(at)/own.txt&to=\(at)/renamed.txt")
        out.append(("rename", there("renamed.txt")))
        _ = try await ask("DELETE", dav + (there("renamed.txt") ? "/renamed.txt" : "/own.txt"))
        out.append(("delete", !there("renamed.txt") && !there("own.txt")))
        for name in names(way.folder) where name != "secret.txt" { try Files.fm.removeItem(at: way.folder.appendingPathComponent(name)) }
        return out
    }

    /// The whole table for what this PC may see now. `share`: nil, it may see nothing.
    private func wrong(_ share: PCShare, _ who: String) async throws -> [String] {
        var wrong: [String] = []
        for way in ways {
            show(way)
            let open = way.isOpen(share)
            for (what, through) in try await tries(way) where through != open {
                wrong.append("\(who) with \(share.names.joined(separator: ", ")): \(way.name), \(what) is \(through ? "open" : "closed")")
            }
        }
        // What the lists above these folders say. Nothing that is closed stands there, not even its name.
        let panes = ways.filter { $0.pane != nil }
        for way in panes {
            show(way)
            let roots = (try await ask("GET", "/_nx_usb/roots").json["roots"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }.filter { $0 != "photos" }
            let dav = try await ask("PROPFIND", "/dav/").text
            for (root, open) in [("app_files", share.appFiles), ("on_my_iphone", share.onMyIPhone), ("icloud_drive", share.iCloudDrive), (way.root, way.isOpen(share))] {
                if roots.contains(root) != open || dav.contains("/dav/\(root)/") != open { wrong.append("\(who) with \(share.names.joined(separator: ", ")): \(root) in the list of places, with \(way.name)") }
            }
        }
        inPanes = []
        for (text, what) in [(try await ask("GET", "/_nx_usb/files/list?root=on_my_iphone&path=/").text, "list"), (try await ask("PROPFIND", "/dav/on_my_iphone/").text, "WebDAV"),
                             (try await ask("GET", "/_nx_usb/files/search?root=on_my_iphone&path=/&q=\(mark)").text, "search")] {
            let app = what == "search" ? text.contains(#""\#(mark)""#) : text.contains(">\(Places.appName)<") || text.contains(#""\#(Places.appName)""#)
            if app != (share.onMyIPhone && share.appFiles) { wrong.append("\(who) with \(share.names.joined(separator: ", ")): App files in On My iPhone, \(what)") }
            if text.contains(mark + "-mine") != share.onMyIPhone { wrong.append("\(who) with \(share.names.joined(separator: ", ")): the added folder in On My iPhone, \(what)") }
        }
        let photos = try await ask("GET", "/_nx_usb/photos/albums")
        if (photos.text == closed) == share.photos { wrong.append("\(who) with \(share.names.joined(separator: ", ")): Photos") }
        return wrong
    }

    /// Each of the four places on and off, with each way in. Nothing else may be open: with all four off, or without a list that can be read, nothing is.
    func testB87APlaceThatIsOffIsClosedOnEveryWay() async throws {
        defer { end() }
        try await begin()
        for number in 0..<8 {
            let share = share(number & 1 != 0, number & 2 != 0, number & 4 != 0, photos: number == 0 || number == 7)
            TrustedPCShares.shared.set([pc: share])
            let wrong = try await wrong(share, "A PC")
            XCTAssertEqual(wrong, [])
        }
        // A list that can't be read: this PC has none.
        TrustedPCShares.shared.set([:])
        let nothing = try await wrong(.closed, "A PC without a list")
        XCTAssertEqual(nothing, [])
    }

    /// The same with the PIN and its switches.
    func testB87ThePINsSwitchesCountOnEveryWayToo() async throws {
        defer { end() }
        try await begin()
        secret = bridge.pairingPin
        for share in [share(true, true, true), share(false, true, true), share(true, false, true), share(true, true, false), share(false, false, false)] {
            (settings.sharePhotos, settings.shareAppFiles, settings.shareOnMyIPhone, settings.shareICloudDrive) = (share.photos, share.appFiles, share.onMyIPhone, share.iCloudDrive)
            let wrong = try await wrong(share, "The PIN")
            XCTAssertEqual(wrong, [])
        }
    }

    /// A connection of its own, so that a file can stand still in the middle.
    private nonisolated static func dial(_ port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard fd >= 0, result == 0 else { _ = close(fd); throw ExplorerError("No connection.") }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }
    private nonisolated static func say(_ data: Data, _ fd: Int32) {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                if n <= 0 { return }
                sent += n
            }
        }
    }
    /// Until the end, or so many bytes.
    private nonisolated static func hear(_ fd: Int32, atMost: Int = .max) -> Data {
        var all = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while all.count < atMost {
            let n = recv(fd, &buffer, min(buffer.count, atMost - all.count), 0)
            if n <= 0 { break }
            all.append(contentsOf: buffer[0..<n])
        }
        return all
    }
    private func off(_ place: WritableKeyPath<PCShare, Bool>) -> PCShare {
        var share = share(true, true, true)
        share[keyPath: place] = false
        return share
    }

    /// The place of a running copy is closed, on each way in. The copy stops, nothing is published after that, and nothing of it stays.
    func testB87WhatRunsStopsWhenItsPlaceIsClosed() async throws {
        defer { end() }
        try await begin()
        let port = bridge.iphonePort, key = self.key, size = 24 << 20, half = Data(repeating: 65, count: 1 << 20)
        for way in ways {
            show(way)
            let root = "root=\(way.root)&path=\(Self.coded(way.path))"
            func open() { TrustedPCShares.shared.set([pc: share(true, true, true)]) }
            func close() { TrustedPCShares.shared.set([pc: off(way.lies)]) }

            // An upload in pieces: all bytes are there, and then the place is closed.
            open()
            let begun = try await ask("POST", "/_nx_usb/upload/init?\(root)/late.txt&size=3&overwrite=0")
            let id = try XCTUnwrap(begun.json["id"] as? String, way.name + begun.text)
            let piece = try await ask("PUT", "/_nx_usb/upload/\(id)?offset=0", "new").code
            XCTAssertEqual(piece, 200, way.name)
            close()
            let commit = try await ask("POST", "/_nx_usb/upload/\(id)/commit", "new", sha: true).code
            XCTAssertGreaterThanOrEqual(commit, 400, way.name)
            _ = try await ask("DELETE", "/_nx_usb/upload/\(id)")
            XCTAssertEqual(names(way.folder), ["secret.txt"], way.name + ", in pieces")

            // An upload in one piece, and the place is closed in the middle of it.
            open()
            let head = "PUT /_nx_usb/files/upload?\(root)/late.txt&overwrite=0 HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: \(key)\r\nContent-Length: \(2 * half.count)\r\n\r\n"
            let up = try Self.dial(port)
            await Task.detached { Self.say(Data(head.utf8) + half, up) }.value
            for _ in 0..<300 where names(way.folder).count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(names(way.folder).count, 2, way.name + ", nothing has begun")
            close()
            let answer = await Task.detached { () -> String in
                Self.say(half, up)
                return String(decoding: Self.hear(up), as: UTF8.self)
            }.value
            _ = Darwin.close(up)
            XCTAssertFalse(answer.hasPrefix("HTTP/1.1 20"), way.name + answer)
            for _ in 0..<300 where names(way.folder).count > 1 { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(names(way.folder), ["secret.txt"], way.name + ", in one piece")

            // A download, the same.
            open()
            let big = way.folder.appendingPathComponent("big.bin")
            XCTAssertTrue(Files.fm.createFile(atPath: big.path, contents: nil))
            let file = try FileHandle(forWritingTo: big)
            try file.truncate(atOffset: UInt64(size))
            try file.close()
            let down = try Self.dial(port)
            let get = "GET /_nx_usb/files/download?\(root)/big.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: \(key)\r\n\r\n"
            let start = await Task.detached { () -> Data in
                Self.say(Data(get.utf8), down)
                return Self.hear(down, atMost: 65_536)
            }.value
            XCTAssertTrue(start.starts(with: Data("HTTP/1.1 200".utf8)), way.name)
            close()
            let rest = await Task.detached { Self.hear(down).count }.value
            _ = Darwin.close(down)
            XCTAssertLessThan(start.count + rest, size, way.name + ", download")
            try Files.fm.removeItem(at: big)
        }
    }
}

import XCTest
@testable import Newexplorer

/// Build 87: one PC is one device, whatever way it is connected.
@MainActor
final class Build87DevicesTests: XCTestCase {
    private let first = String(repeating: "A1", count: 32), second = String(repeating: "B2", count: 32)
    private let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH"

    private func pc(_ id: String, _ name: String, host: String? = nil, keys: Set<String> = []) -> ServersOnPCs.PC { .init(id: id, name: name, host: host, keys: keys) }
    private func share(_ host: String, _ name: String? = nil, user: String = "reader") -> SavedServer { .share(SavedShare(host: host, share: "Media", user: user, name: name)) }
    private func sftp(_ host: String, _ fingerprint: String = "", user: String = "reader", port: Int = 22, name: String? = nil) -> SavedServer {
        .sftp(SavedSFTPServer(host: host, port: port, user: user, authKind: .password, hostPublicKey: "", fingerprint: fingerprint, displayName: name))
    }
    private func webdav(_ url: String, pin: String? = nil, name: String? = nil) -> SavedServer {
        .webdav(SavedWebDAVServer(urlString: url, authKind: .basic, username: "reader", displayName: name, pinnedCertSHA256: pin))
    }
    private func store() -> ServersOnPCs {
        let name = "Build87DevicesTests." + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return ServersOnPCs(defaults: UserDefaults(suiteName: name)!)
    }

    /// The key that the server showed when it was saved is one that the PC itself names. The Companion's test has the same key.
    func testB87AnSFTPServerIsThePCWhoseKeyItShows() {
        let print = SFTPKeyTools.fingerprint(for: key)
        XCTAssertEqual(print, "SHA256:Xwf1F1twb7OWkX0RHLAYcOHheyzkRKOixNua4jB32k0")
        let pcs = [pc(first, "Office-PC", keys: [print, "SHA256:other"]), pc(second, "Workshop-PC", keys: ["SHA256:third"])]
        XCTAssertEqual(ServersOnPCs.match(sftp("192.0.2.77", print), pcs: pcs, answer: nil), .on(first), "no address and no name is needed for it")
        XCTAssertEqual(ServersOnPCs.match(sftp("192.0.2.77", "SHA256:nobody"), pcs: pcs, answer: nil), .none)
        XCTAssertEqual(ServersOnPCs.match(sftp("192.0.2.77"), pcs: pcs, answer: nil), .none, "one that was saved without a key")
        // Two PCs from one copy of Windows have the same keys: that isn't certain.
        let twins = [pc(first, "Office-PC", keys: [print]), pc(second, "Workshop-PC", keys: [print])]
        XCTAssertEqual(ServersOnPCs.match(sftp("192.0.2.77", print), pcs: twins, answer: nil), .ask(first))
        XCTAssertEqual(ServersOnPCs.match(sftp("192.0.2.77", print), pcs: twins, answer: .init(not: [first])), .on(second))
        // A WebDAV server with the certificate of the PC.
        XCTAssertEqual(ServersOnPCs.match(webdav("https://192.0.2.5:8443", pin: first.lowercased()), pcs: pcs, answer: nil), .on(first))
    }

    /// The details of a PC bring its keys, and an older Companion or anything else in their place brings none.
    func testB87ThePCSaysItsKeys() throws {
        let some = try XCTUnwrap(PCDetails(Data(#"{"kind": "laptop", "ssh_keys": ["SHA256:one", 5, "MD5:no", "SHA256:two"]}"#.utf8)))
        XCTAssertEqual(some.sshKeys, ["SHA256:one", "SHA256:two"])
        XCTAssertNil(try XCTUnwrap(PCDetails(Data(#"{"kind": "laptop"}"#.utf8))).sshKeys)
        // What an older app has written down can still be read.
        let old = try JSONDecoder().decode(PCDetails.self, from: Data(#"{"laptop": true, "drives": []}"#.utf8))
        XCTAssertNil(old.sshKeys)
        var row = PCRow(server: SavedWebDAVServer(urlString: "https://192.0.2.21:8443", authKind: .token, username: "", pinnedCertSHA256: first, isCompanion: true),
                        fingerprint: first, title: "Office-PC")
        row.last.details = some
        XCTAssertEqual(row.known, pc(first, "Office-PC", host: "192.0.2.21", keys: ["SHA256:one", "SHA256:two"]))
        row.server = nil
        XCTAssertNil(row.known, "a PC that is only on the cable")
    }

    /// A name or an address never decides, it only asks. Without either nobody is asked.
    func testB87ANameOrAnAddressOnlyAsks() {
        let pcs = [pc(first, "Office-PC", host: "192.0.2.21"), pc(second, "Workshop-PC", host: "192.0.2.22")]
        for (server, result) in [
            (share("office-pc"), .ask(first)), (share("Office-PC.local"), .ask(first)), (share("192.0.2.50", "WORKSHOP-PC"), .ask(second)),
            (share("192.0.2.22"), .ask(second)), (share("192.0.2.22", "OFFICE-PC"), .ask(second)), (sftp("office-pc.fritz.box"), .ask(first)),
            (webdav("http://192.0.2.21:5005/files"), .ask(first)), (webdav("https://files.example.com", name: "Office-PC"), .ask(first)),
            (share("storage"), .none), (share("192.0.2.99"), .none), (share("192.0.2.2"), .none), (share("office-pc.example.com"), .none),
        ] as [(SavedServer, ServersOnPCs.Match)] {
            XCTAssertEqual(ServersOnPCs.match(server, pcs: pcs, answer: nil), result, "\(server)")
        }
    }

    /// Yes and No are asked once, they stay after a new start, and a wrong one can be taken apart.
    func testB87TheAnswerStaysAndCanBeTakenBack() {
        let name = "Build87DevicesTests." + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let media = share("office-pc"), pcs = [pc(first, "Office-PC", host: "192.0.2.21")]
        func match(_ store: ServersOnPCs) -> ServersOnPCs.Match { ServersOnPCs.match(media, pcs: pcs, answer: store.answers[media.id]) }
        ServersOnPCs(defaults: defaults).yes(media, first)
        var store = ServersOnPCs(defaults: defaults)
        XCTAssertEqual(match(store), .on(first))
        XCTAssertEqual(ServersOnPCs.match(media, pcs: [], answer: store.answers[media.id]), .none, "the PC isn't in the list now")
        // "This isn't on this PC": nobody asks again.
        store.no(media, first)
        store = ServersOnPCs(defaults: defaults)
        XCTAssertEqual(match(store), .none)
        // "This is one of my PCs".
        store.yes(media, first)
        XCTAssertEqual(match(store), .on(first))
        // The share is removed and saved again: it may be another one.
        store.forgot(media.id)
        XCTAssertEqual(match(ServersOnPCs(defaults: defaults)), .ask(first))
    }

    /// Also one that was put there by its key. And a No for one PC doesn't count for another.
    func testB87ACertainOneCanBeTakenApartToo() {
        let store = store(), server = sftp("office-pc", "SHA256:one")
        let pcs = [pc(first, "Office-PC", keys: ["SHA256:one"]), pc(second, "Office-PC")]
        func match() -> ServersOnPCs.Match { ServersOnPCs.match(server, pcs: pcs, answer: store.answers[server.id]) }
        XCTAssertEqual(match(), .on(first))
        store.no(server, first)
        XCTAssertEqual(match(), .ask(second))
        store.no(server, second)
        XCTAssertEqual(match(), .none)
    }

    /// Behind the same address stands another device now: it shows another key. So the yes of before doesn't count for it.
    func testB87AnotherKeyEndsTheYes() {
        let store = store(), before = sftp("office-pc", "SHA256:one"), after = sftp("office-pc", "SHA256:two")
        XCTAssertEqual(before.id, after.id)
        store.yes(before, first)
        let pcs = [pc(first, "Office-PC")]
        XCTAssertEqual(ServersOnPCs.match(before, pcs: pcs, answer: store.answers[before.id]), .on(first))
        XCTAssertEqual(ServersOnPCs.match(after, pcs: pcs, answer: store.answers[after.id]), .ask(first))
        // A WebDAV server at a new address, with the same certificate, is the same one.
        let old = webdav("https://192.0.2.5/dav", pin: second), new = webdav("https://192.0.2.6/dav", pin: second)
        store.yes(old, first)
        store.moved(from: old.id, to: new.id)
        XCTAssertNil(store.answers[old.id])
        XCTAssertEqual(ServersOnPCs.match(new, pcs: pcs, answer: store.answers[new.id]), .on(first))
    }

    func testB87EachServerStandsInOnePlace() {
        let store = store(), pcs = [pc(first, "Office-PC", keys: ["SHA256:one"]), pc(second, "Workshop-PC")]
        let servers = [share("office-pc"), share("storage"), sftp("192.0.2.77", "SHA256:one"), sftp("storage"), webdav("https://files.example.com")]
        store.yes(servers[4], second)
        let sorted = ServersOnPCs.sort(servers, pcs: pcs, answers: store.answers)
        XCTAssertEqual(sorted, .init(on: [first: [servers[2]], second: [servers[4]]], others: [servers[0], servers[1], servers[3]], asks: [servers[0].id: first]))
    }

    /// A row has a short name, and not the user name with the address.
    func testB87OtherServersHaveAShortName() {
        XCTAssertEqual(sftp("storage.local").shortName, "storage")
        XCTAssertEqual(sftp("192.0.2.5", port: 2222).shortName, "192.0.2.5")
        XCTAssertEqual(sftp("192.0.2.5", name: "reader@192.0.2.5").shortName, "192.0.2.5")
        XCTAssertEqual(sftp("192.0.2.5", name: "Printer").shortName, "Printer")
        XCTAssertEqual(share("192.0.2.5", "STORAGE").shortName, "STORAGE/Media")
        XCTAssertEqual(webdav("https://files.example.com/dav").shortName, "files.example.com")
        // Two that read the same say more.
        let one = sftp("storage", user: "reader"), two = sftp("storage", user: "writer", port: 2222), nas = share("storage")
        XCTAssertEqual([one, two, nas].map { $0.line(beside: [one, two, nas]) }, ["SFTP · reader", "SFTP · writer, port 2222", "SMB"])
    }

    /// The bubble under the sign shows all ways. One that isn't there now is grey, and the one in use can't be chosen again.
    func testB87TheSignShowsAllWaysToAPC() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var row = PCRow(server: SavedWebDAVServer(urlString: "https://192.0.2.21:8443", authKind: .token, username: "", pinnedCertSHA256: first, isCompanion: true),
                        fingerprint: first, title: "Office-PC")
        row.record = PCTrustRecord(fingerprint: first, name: "Office-PC", pairingID: "", state: .trusted)
        let media = share("192.168.1.5"), far = sftp("files.example.com")
        func ways(_ row: PCRow, open: Set<String> = [], onWiFi: Bool = true) -> [String] {
            row.ways(servers: [media, far], open: open, onWiFi: onWiFi, built: true, now: now).map { $0.title + ($0.inUse ? " used" : $0.canChoose ? " can" : " grey") }
        }
        XCTAssertEqual(ways(row), ["Cable grey", "Wi-Fi grey", "Away grey", "SMB · Media can", "SFTP can"], "the Companion isn't there, and the share can be")
        XCTAssertEqual(ways(row, onWiFi: false), ["Cable grey", "Wi-Fi grey", "Away grey", "SMB · Media grey", "SFTP can"], "only what stands in the internet")
        row.cable = true
        XCTAssertEqual(ways(row, open: [media.id]), ["Cable used", "Wi-Fi can", "Away grey", "SMB · Media used", "SFTP can"])
        XCTAssertEqual(ways(row, onWiFi: false)[1], "Wi-Fi grey")
        row.wifi = true
        row.wantsWiFi = true
        XCTAssertEqual(Array(ways(row).prefix(2)), ["Cable can", "Wi-Fi used"])
        row.record?.disconnected = true
        XCTAssertEqual(Array(ways(row).prefix(3)), ["Cable grey", "Wi-Fi grey", "Away grey"], "disconnected here")
        // From outside.
        row.record?.disconnected = false
        row.cable = false
        row.wifi = false
        row.record?.awayKey = AwayKey(number: "one", certificate: Data([1]), at: now)
        row.record?.away = PCAway(["allowed": true, "key": true, "open": true, "left": 3600], now: now)
        XCTAssertEqual(ways(row, onWiFi: false)[2], "Away can")
        row.away = true
        XCTAssertEqual(ways(row, onWiFi: false)[2], "Away used")
    }

    /// The PCs that are here, or the one that was here last. Their ways stand as rows, so the words don't say them again.
    func testB87TheWordsLeaveOutWhatStandsInTheRows() {
        func row(_ id: String, _ name: String, seen: TimeInterval?, wifi: Bool = false) -> PCRow {
            var row = PCRow(server: nil, fingerprint: id, title: name)
            row.record = PCTrustRecord(fingerprint: id, name: name, pairingID: "", state: .trusted)
            row.wifi = wifi
            row.last.seen = seen.map(Date.init(timeIntervalSince1970:))
            return row
        }
        XCTAssertEqual(PCRow.onTheSign([row(first, "Office-PC", seen: 5), row(second, "Workshop-PC", seen: 9)]).map(\.title), ["Workshop-PC"])
        XCTAssertEqual(PCRow.onTheSign([row(first, "Office-PC", seen: 5, wifi: true), row(second, "Workshop-PC", seen: 9)]).map(\.title), ["Office-PC"])
        XCTAssertEqual(PCRow.onTheSign([]), [])
        let details = ConnectionIndicator.details([.companionWiFi, .smb], active: [.companionWiFi], wifiPC: "Office-PC", panePeers: [(.smb, "Office-PC")])
        XCTAssertEqual(ConnectionIndicator.bubble(details, browsing: true, listed: ["Office-PC"]), .init(title: "Office-PC", lines: ["The PC is browsing this iPhone now."]))
        let two = ConnectionIndicator.details([.companionWiFi, .smb], active: [.smb], wifiPC: "Office-PC", panePeers: [(.smb, "STORAGE")])
        XCTAssertEqual(ConnectionIndicator.bubble(two, listed: ["Office-PC"]), .init(title: "Connected", lines: ["STORAGE: SMB, in use now."]))
    }

    /// A new way to the same PC keeps the folder that is open. Another folder of the PC, or another PC, begins at the top.
    func testB87AnotherWayKeepsTheOpenFolder() async throws {
        let plans = "0123456789abcdef", office = try PCWithFolders()
        let url = try office.start()
        defer { office.stop() }
        let old = try await WebDAVSession.connect(url: url, link: .usb, auth: .none, displayName: "Office-PC")
        let new = try await WebDAVSession.connect(url: url, link: .usb, auth: .none, displayName: "Office-PC")
        let other = try await WebDAVSession.connect(url: url, link: .usb, auth: .none, displayName: "Office-PC", place: plans)
        defer { for one in [old, new, other] { one.disconnect() } }
        XCTAssertEqual(Location.webdav(old, "/Work/Drawings").folder(for: new), "/Work/Drawings")
        XCTAssertEqual(Location.webdav(old, "/Work/Drawings").folder(for: other), "/")
        XCTAssertEqual(Location.appFiles.folder(for: new), "/")
    }

    /// What was said about a share goes with the share. Saved again, it may be another one.
    func testB87ARemovedShareTakesItsAnswerWithIt() {
        let item = SavedShare(host: "build87-fixture", share: "Media", user: "reader")
        defer { SavedShares.shared.forget(item) }
        SavedShares.shared.remember(item, password: "fixture")
        XCTAssertTrue(SavedServer.all.contains(.share(item)))
        ServersOnPCs.shared.yes(.share(item), first)
        SavedShares.shared.remember(item, password: "another")
        XCTAssertEqual(ServersOnPCs.shared.answers[SavedServer.id(item)]?.pc, first, "a new password changes nothing")
        SavedShares.shared.forget(item)
        XCTAssertNil(ServersOnPCs.shared.answers[SavedServer.id(item)])
    }
}

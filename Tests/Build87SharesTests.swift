import CryptoKit
import XCTest
@testable import Newexplorer

/// Build 87: what each trusted PC may see of this iPhone, and what it may do there.
@MainActor
final class Build87SharesTests: XCTestCase {
    private let one = String(repeating: "A1", count: 32), two = String(repeating: "B2", count: 32)
    private let key = "shares-key-0123456789abcdefghijklmnopqrstuv"

    override func tearDown() {
        TrustedPCKeys.shared.set([])
        TrustedPCShares.shared.set([:])
        super.tearDown()
    }

    private func share(_ level: PCLevel, app: Bool = true) -> PCShare {
        var share = PCShare()
        (share.photos, share.appFiles, share.onMyIPhone, share.level) = (true, app, true, level)
        return share
    }

    /// Each request needs a level, and who has less is told why.
    func testB87WhatEachRequestToThisIPhoneNeeds() {
        let look = [("GET", "/_nx_usb/files/list"), ("HEAD", "/_nx_usb/files/download"), ("GET", "/_nx_usb/files/check"), ("GET", "/_nx_usb/photos/thumb"),
                    ("PROPFIND", "/dav/app_files/a"), ("GET", "/dav/app_files/a")]
        let add = [("PUT", "/_nx_usb/files/upload"), ("POST", "/_nx_usb/files/mkdir"), ("POST", "/_nx_usb/upload/init"), ("PUT", "/_nx_usb/upload/1"),
                   ("POST", "/_nx_usb/upload/1/commit"), ("PUT", "/dav/app_files/a"), ("MKCOL", "/dav/app_files/a")]
        let all = [("POST", "/_nx_usb/files/rename"), ("DELETE", "/_nx_usb/files/item"), ("DELETE", "/dav/app_files/a"), ("MOVE", "/dav/app_files/a"),
                   ("COPY", "/dav/app_files/a"), ("POST", "/_nx_usb/files/something"), ("DELETE", "/_nx_usb/photos/item")]
        for (needs, list) in [(PCLevel.look, look), (.add, add), (.all, all)] {
            for (method, path) in list { XCTAssertEqual(PhoneGate.needs(method, path), needs, method + " " + path) }
        }
        // The state of an upload, and its end, need nothing. Otherwise one could not be stopped after a level was taken away.
        for (method, path) in [("GET", "/_nx_usb/upload/1/status"), ("DELETE", "/_nx_usb/upload/1"), ("GET", "/_nx_usb/roots"), ("GET", "/_nx_usb/device"),
                               ("POST", "/_nx_usb/clipboard"), ("POST", "/_nx_usb/transfer-status")] {
            XCTAssertNil(PhoneGate.needs(method, path), path)
        }
        let list = ("GET", "/_nx_usb/files/list"), mkdir = ("POST", "/_nx_usb/files/mkdir"), item = ("DELETE", "/_nx_usb/files/item")
        func no(_ request: (String, String), _ share: PCShare, _ query: [String: String] = [:]) -> String? { PhoneGate.whyNot(request.0, request.1, query, share) }
        XCTAssertNil(no(list, share(.look)))
        XCTAssertEqual(no(mkdir, share(.look)), "On this iPhone, this PC may only look and copy.")
        XCTAssertNil(no(mkdir, share(.add)))
        XCTAssertEqual(no(item, share(.add)), "On this iPhone, this PC may look, copy and add. What is there already stays as it is.")
        XCTAssertNil(no(item, share(.all)))

        // A closed place. Without a name it is App files. A folder that is open in a pane isn't one of the four.
        let closed = "This iPhone doesn’t open this place for this PC."
        XCTAssertEqual(no(list, share(.all, app: false)), closed)
        XCTAssertEqual(no(list, share(.all), ["root": "icloud_drive"]), closed)
        XCTAssertNil(no(list, share(.all, app: false), ["root": "on_my_iphone"]))
        XCTAssertNil(no(list, share(.all, app: false), ["root": "pane_a"]))
        // Its name says nothing about its place. With nothing open it is closed at once, and otherwise as soon as it is known where it lies.
        XCTAssertEqual(no(list, .closed, ["root": "pane_a"]), closed)
        XCTAssertEqual(PhoneGate.whyNot("GET", "/_nx_usb/files/list", ["root": "pane_a"], lies: "app_files", share(.all, app: false)), closed)
        XCTAssertNil(PhoneGate.whyNot("GET", "/_nx_usb/files/list", ["root": "pane_a"], lies: "on_my_iphone", share(.all, app: false)))
        XCTAssertEqual(no(list, share(.all), ["root": "something"]), closed)
        XCTAssertEqual(no(("PROPFIND", "/dav/app_files"), share(.all, app: false)), closed)
        XCTAssertNil(no(("PROPFIND", "/dav"), share(.all, app: false)))
        XCTAssertEqual(no(("GET", "/_nx_usb/photos/preview"), .closed), closed)
        // A piece of an upload doesn't name its place, so the upload does.
        XCTAssertEqual(PhoneGate.whyNot("PUT", "/_nx_usb/upload/1", [:], root: "app_files", share(.all, app: false)), closed)
        XCTAssertEqual(PhoneGate.whyNot("POST", "/_nx_usb/upload/1/commit", [:], root: "on_my_iphone", lies: "app_files", share(.all, app: false)), closed)
    }

    /// The place of a folder is where it really lies, not the way that led to it.
    func testB87WhereAFolderReallyLies() {
        let app = "/var/mobile/Containers/Data/Application/1/Documents", drive = "/var/mobile/Library/Mobile Documents/com~apple~CloudDocs"
        for (path, given, place) in [(app, nil, "app_files"), (app + "/Work/a.txt", .onMyIPhone, "app_files"), (app + "2/Work", nil, "on_my_iphone"),
                                     (drive, nil, "icloud_drive"), (drive + "/Work", .onMyIPhone, "icloud_drive"), ("/var/mobile/Library/Mobile Documents/iCloud~x/Documents", nil, "icloud_drive"),
                                     ("/var/mobile/elsewhere", .iCloudDrive, "icloud_drive"), ("/var/mobile/Containers/Shared/AppGroup/2/File Provider Storage/Work", nil, "on_my_iphone")]
            as [(String, Place?, String)] {
            XCTAssertEqual(PhonePlace.of(path, in: given, app: app), place, path)
        }
        XCTAssertEqual(PhonePlace.of(Location.documents.appendingPathComponent("not here yet/a.txt"), in: .onMyIPhone), "app_files")
        XCTAssertEqual(PhonePlace.real(URL(fileURLWithPath: "/private/var/not here yet")), PhonePlace.real(URL(fileURLWithPath: "/var/not here yet")))
    }

    /// What was set for everybody is taken over, and a PC that had less never gets more by itself.
    func testB87WhatIsSetTodayIsTakenOverForEachPC() throws {
        let start = PCShare(USBSharePolicy(sharePhotos: false, shareAppFiles: true, shareOnMyIPhone: true, shareICloudDrive: false))
        XCTAssertEqual(start.names, ["App files", "On My iPhone"])
        XCTAssertEqual(start.level, .all)
        let first = PCShare.list([:], trusted: [one], known: [one, two], start: start)
        XCTAssertEqual(first, [one: start], "one that isn't trusted has none")
        // A new PC starts with what is set then. The first one keeps its own, also when its trust has ended.
        let less = share(.look)
        XCTAssertEqual(PCShare.list([one: less], trusted: [one, two], known: [one, two], start: start), [one: less, two: start])
        XCTAssertEqual(PCShare.list([one: less], trusted: [], known: [one], start: start), [one: less])
        XCTAssertEqual(PCShare.list([one: less], trusted: [], known: [], start: start), [:], "removed from this iPhone")
        // A list that can't be read opens nothing.
        XCTAssertEqual(PCShare.list(nil, trusted: [one], known: [one], start: start), [one: .closed])

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "B87-shares-" + UUID().uuidString))
        XCTAssertEqual(PCShare.saved(defaults), [:])
        PCShare.save([one: less], defaults)
        XCTAssertEqual(PCShare.saved(defaults), [one: less])
        defaults.set(Data("{".utf8), forKey: PCShare.key)
        XCTAssertNil(PCShare.saved(defaults))
        // From a later version: a word that isn't known gives no more than looking, and what isn't there is closed.
        defaults.set(Data(#"{"\#(one)":{"appFiles":true,"level":"print","more":1}}"#.utf8), forKey: PCShare.key)
        let read = try XCTUnwrap(PCShare.saved(defaults)?[one])
        XCTAssertEqual(read.level, .look)
        XCTAssertEqual(read.names, ["App files"])
    }

    /// The server asks by the certificate of the PC. With the PIN the switches for everybody count, and a PC without an entry gets nothing.
    func testB87ThePINKeepsTheSwitchesForEverybody() {
        let policy = USBSharePolicy(sharePhotos: true, shareAppFiles: false, shareOnMyIPhone: false, shareICloudDrive: false)
        let list = TrustedPCShares()
        list.set([one: share(.add)])
        XCTAssertEqual(list.of(nil, policy: { policy }), PCShare(policy))
        XCTAssertEqual(list.of(nil, policy: { policy }).level, .all)
        XCTAssertEqual(list.of(one, policy: { policy }), share(.add))
        XCTAssertEqual(list.of(two, policy: { policy }), .closed)
    }

    /// What a PC may see is kept with its trust, and published before its key.
    func testB87TheShareGoesWithThePC() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "B87-trust-" + UUID().uuidString))
        var record = PCTrustRecord(fingerprint: one, name: "Fixture", pairingID: "pair-1", state: .trusted)
        defaults.set(try JSONEncoder().encode([record]), forKey: TrustedPCs.listKey)
        defaults.set(false, forKey: USBSettings.photosKey)
        let trust = TrustedPCs(defaults: defaults, keys: NoKeys())
        XCTAssertEqual(trust.shares[one]?.names, ["App files", "On My iPhone", "iCloud Drive"])
        XCTAssertEqual(TrustedPCShares.shared.of(one).level, .all)
        // The switches for everybody don't change it any more.
        defaults.set(true, forKey: USBSettings.photosKey)
        trust.setShare(share(.look), of: one)
        trust.setShare(share(.all), of: two)
        XCTAssertNil(trust.shares[two], "nobody knows this one")
        XCTAssertEqual(TrustedPCShares.shared.of(one), share(.look))
        XCTAssertEqual(TrustedPCs(defaults: defaults, keys: NoKeys()).shares, [one: share(.look)], "after the next start")
        // An earlier version has written the list of PCs again, without knowing any of this.
        record.name = "Fixture 2"
        defaults.set(try JSONEncoder().encode([record]), forKey: TrustedPCs.listKey)
        XCTAssertEqual(TrustedPCs(defaults: defaults, keys: NoKeys()).shares, [one: share(.look)])
    }

    private func bytes(_ name: String) -> Data? { try? Data(contentsOf: Location.documents.appendingPathComponent(name)) }

    /// The real server, with a PC that may look, add or do everything, and with the PIN.
    func testB87ThisIPhonesServerKeepsToWhatThePCMay() async throws {
        let bridge = USBBridgeService.shared, settings = USBSettings.shared, mark = "b87-" + UUID().uuidString, before = settings.shareAppFiles
        bridge.stop()
        try bridge.start(iphonePort: 0, reversePort: 0)
        settings.shareAppFiles = true
        let client = URLSession(configuration: .ephemeral), port = bridge.iphonePort, pin = bridge.pairingPin
        defer {
            client.invalidateAndCancel()
            bridge.stop()
            settings.shareAppFiles = before
            for file in (try? FileManager.default.contentsOfDirectory(at: Location.documents, includingPropertiesForKeys: nil)) ?? [] where file.lastPathComponent.contains(mark) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        TrustedPCKeys.shared.set(owned: [(key, one)])
        func ask(_ method: String, _ path: String, _ body: String? = nil, secret: String? = nil, sha: Bool = false) async throws -> (code: Int, json: [String: Any], text: String) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)")))
            request.httpMethod = method
            request.httpBody = body.map { Data($0.utf8) }
            request.setValue(secret ?? key, forHTTPHeaderField: "X-NX-Pin")
            if sha { request.setValue(SHA256.hash(data: Data("new".utf8)).map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: USBUploadDigest.header) }
            let (data, answer) = try await client.data(for: request)
            return (try XCTUnwrap(answer as? HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:],
                    String(decoding: data, as: UTF8.self))
        }
        func upload(_ name: String, _ more: String = "", _ body: String = "new", secret: String? = nil) async throws -> Int {
            try await ask("PUT", "/_nx_usb/files/upload?root=app_files&path=/\(name)\(more)", body, secret: secret).code
        }
        func version(_ name: String) async throws -> String {
            let answer = try await ask("GET", "/_nx_usb/files/check?root=app_files&path=/\(name)", secret: pin).json
            return try XCTUnwrap(answer["version"] as? String)
        }
        let old = mark + "-old.txt", new = mark + "-new.txt", folder = mark + "-folder"
        try Data("old".utf8).write(to: Location.documents.appendingPathComponent(old))
        func changes() async throws -> [Int] {
            let now = try await version(old)
            return [try await upload(new, "&overwrite=0"),
                    try await ask("POST", "/_nx_usb/files/mkdir?root=app_files&path=/\(folder)").code,
                    try await ask("PUT", "/dav/app_files/\(mark)-dav.txt", "new").code,
                    // From here on something that is there would change.
                    try await upload(old, "&overwrite=1&version=\(now)"),
                    try await ask("PUT", "/dav/app_files/\(old)", "new").code,
                    try await ask("POST", "/_nx_usb/upload/init?root=app_files&path=/\(old)&size=3&overwrite=1&version=\(now)").code,
                    try await ask("POST", "/_nx_usb/files/rename?root=app_files&from=/\(old)&to=/\(mark)-other.txt&version=\(now)").code,
                    try await ask("DELETE", "/_nx_usb/files/item?root=app_files&path=/\(old)&version=\(now)").code,
                    try await ask("DELETE", "/dav/app_files/\(old)").code]
        }
        func sees() async throws -> Bool { try await ask("GET", "/_nx_usb/files/list?root=app_files&path=/").text.contains(old) }

        TrustedPCShares.shared.set([one: share(.look)])
        let level = try await ask("GET", "/_nx_usb/roots").json["level"] as? String
        XCTAssertEqual(level, "look")
        var may = try await sees(), codes = try await changes()
        XCTAssertTrue(may)
        XCTAssertEqual(codes, Array(repeating: 403, count: 9))
        XCTAssertNil(bytes(new))

        TrustedPCShares.shared.set([one: share(.add)])
        codes = try await changes()
        XCTAssertEqual(codes, [201, 201, 201, 403, 403, 403, 403, 403, 403])
        // The PC's question "Name already exists" goes by this answer: no Replace with "add", and the date of what is there.
        let check = try await ask("GET", "/_nx_usb/files/check?root=app_files&path=/\(old)").json
        XCTAssertEqual(check["level"] as? String, "add")
        XCTAssertNotNil(check["mtime"] as? Double)
        XCTAssertEqual(bytes(new), Data("new".utf8))
        XCTAssertEqual(bytes(old), Data("old".utf8))

        // The place is closed for this PC, and the PIN goes on as before.
        TrustedPCShares.shared.set([one: share(.all, app: false)])
        may = try await sees()
        XCTAssertFalse(may)
        let roots = try await ask("GET", "/_nx_usb/roots").json["roots"] as? [[String: Any]], dav = try await ask("PROPFIND", "/dav").text
        XCTAssertFalse((roots ?? []).contains { $0["id"] as? String == "app_files" })
        XCTAssertFalse(dav.contains("app_files"))
        var code = try await upload(mark + "-closed.txt")
        XCTAssertEqual(code, 403)
        code = try await upload(old, "&overwrite=1&version=\(try await version(old))", "pin", secret: pin)
        XCTAssertEqual(code, 200)
        XCTAssertEqual(bytes(old), Data("pin".utf8))

        // It is taken away while an upload runs: first the replacing, then the adding. What was begun can still be ended.
        for (level, file) in [(PCLevel.add, old), (.look, mark + "-late.txt")] {
            TrustedPCShares.shared.set([one: share(.all)])
            let more = file == old ? "&overwrite=1&version=\(try await version(old))" : ""
            let begun = try await ask("POST", "/_nx_usb/upload/init?root=app_files&path=/\(file)&size=3\(more)")
            let id = try XCTUnwrap(begun.json["id"] as? String)
            code = try await ask("PUT", "/_nx_usb/upload/\(id)?offset=0", "new").code
            XCTAssertEqual(code, 200)
            TrustedPCShares.shared.set([one: share(level)])
            code = try await ask("POST", "/_nx_usb/upload/\(id)/commit", sha: true).code
            XCTAssertEqual(code, 403, level.rawValue)
            XCTAssertEqual(bytes(file), file == old ? Data("pin".utf8) : nil)
            code = try await ask("DELETE", "/_nx_usb/upload/\(id)").code
            XCTAssertTrue([200, 404].contains(code), "\(code)")
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: Location.documents.path).filter { $0.hasPrefix(".NX-usb-up-") }
        XCTAssertEqual(left, [])
    }
}

private final class NoKeys: TrustKeyStoring {
    func get(account: String) -> String? { nil }
    @discardableResult func set(_ secret: String, account: String) -> Bool { true }
    func remove(account: String) {}
}

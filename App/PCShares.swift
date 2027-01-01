import Foundation

// Build 87: what each trusted PC may see of this iPhone, and what it may do there. It is the other direction of PCPlaces.swift, with the same
// three levels. This iPhone decides, so here it is a lock: its own server asks `PhoneGate` before every request.

/// One for the whole PC: the four places, and one level for all of them.
struct PCShare: Codable, Equatable, Sendable {
    var photos = false
    var appFiles = false
    var onMyIPhone = false
    var iCloudDrive = false
    var level = PCLevel.look

    /// For a PC whose list can't be read.
    static let closed = PCShare()

    init() {}
    /// The switches for everybody, as they were before Build 87. Then a PC could do everything.
    init(_ policy: USBSharePolicy, level: PCLevel = .all) {
        photos = policy.sharePhotos
        appFiles = policy.shareAppFiles
        onMyIPhone = policy.shareOnMyIPhone
        iCloudDrive = policy.shareICloudDrive
        self.level = level
    }
    /// What isn't there is closed.
    init(from decoder: Decoder) throws {
        let list = try decoder.container(keyedBy: CodingKeys.self)
        photos = try list.decodeIfPresent(Bool.self, forKey: .photos) ?? false
        appFiles = try list.decodeIfPresent(Bool.self, forKey: .appFiles) ?? false
        onMyIPhone = try list.decodeIfPresent(Bool.self, forKey: .onMyIPhone) ?? false
        iCloudDrive = try list.decodeIfPresent(Bool.self, forKey: .iCloudDrive) ?? false
        level = try list.decodeIfPresent(PCLevel.self, forKey: .level) ?? .look
    }

    /// The four places by the names that the PC uses for them. A folder that is open in a pane has another one.
    func opens(_ root: String) -> Bool {
        switch root {
        case "photos": return photos
        case "app_files": return appFiles
        case "on_my_iphone": return onMyIPhone
        case "icloud_drive": return iCloudDrive
        default: return true
        }
    }

    var names: [String] {
        [photos ? "Photos" : nil, appFiles ? "App files" : nil, onMyIPhone ? "On My iPhone" : nil, iCloudDrive ? "iCloud Drive" : nil].compactMap { $0 }
    }

    /// Apart from the list of PCs: an earlier version that saves that list would drop a field it doesn't know, and then this PC could do everything again.
    static let key = "pcShares.v1"
    /// Nil: a list is there and can't be read.
    static func saved(_ defaults: UserDefaults) -> [String: PCShare]? {
        guard let data = defaults.object(forKey: key) else { return [:] }
        return (data as? Data).flatMap { try? JSONDecoder().decode([String: PCShare].self, from: $0) }
    }
    static func save(_ list: [String: PCShare], _ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(list) { defaults.set(data, forKey: key) }
    }

    /// The list for these PCs. One that is trusted and has no entry yet gets what is set for everybody. One that isn't here any more loses its
    /// own, but not one whose trust has only ended: trusted again, it may do no more than before.
    static func list(_ before: [String: PCShare]?, trusted: Set<String>, known: Set<String>, start: PCShare) -> [String: PCShare] {
        var list = (before ?? [:]).filter { known.contains($0.key) }
        for pc in trusted where list[pc] == nil { list[pc] = before == nil ? .closed : start }
        return list
    }
}

/// The same, readable from the iPhone's server threads, by the PC's certificate.
final class TrustedPCShares: @unchecked Sendable {
    static let shared = TrustedPCShares()
    private let lock = NSLock()
    private var list: [String: PCShare] = [:]

    func set(_ new: [String: PCShare]) { lock.withLock { list = new } }
    /// Nil: the request came with the PIN, for which the switches for everybody count.
    func of(_ pc: String?, policy: () -> USBSharePolicy = { USBSettings.currentPolicy() }) -> PCShare {
        guard let pc else { return PCShare(policy()) }
        return lock.withLock { list[pc] } ?? .closed
    }
}

/// What a request to this iPhone's server needs. Each request is asked here first, so a new one can't be forgotten.
enum PhoneGate {
    /// Nil: it opens no place (the details of this iPhone, a text, the state of a copy), or it ends an upload of its own.
    static func needs(_ method: String, _ path: String) -> PCLevel? {
        if path == "/dav" || path.hasPrefix("/dav/") {
            switch method {
            case "OPTIONS", "PROPFIND", "GET", "HEAD": return .look
            case "PUT", "MKCOL": return .add
            default: return .all
            }
        }
        if path.hasPrefix("/_nx_usb/photos/") { return method == "GET" || method == "HEAD" ? .look : .all }
        if path.hasPrefix("/_nx_usb/upload/") { return method == "GET" || method == "DELETE" ? nil : .add }
        guard path.hasPrefix("/_nx_usb/files/") else { return nil }
        switch (method, path) {
        case ("GET", _), ("HEAD", _): return .look
        case (_, "/_nx_usb/files/upload"), (_, "/_nx_usb/files/mkdir"): return .add
        default: return .all
        }
    }

    /// The place that it is about. Nil: none, or a piece of an upload, whose place the upload knows.
    static func root(_ path: String, _ query: [String: String]) -> String? {
        if path.hasPrefix("/dav/") { return path.split(separator: "/").dropFirst().first.map(String.init) }
        if path.hasPrefix("/_nx_usb/photos/") { return "photos" }
        if path.hasPrefix("/_nx_usb/files/") || path == "/_nx_usb/upload/init" { return query["root"] ?? "app_files" }
        return nil
    }

    /// Why this request can't be answered. Nil: it can.
    static func whyNot(_ method: String, _ path: String, _ query: [String: String], root known: String? = nil, _ share: PCShare) -> String? {
        guard let needs = needs(method, path) else { return nil }
        if let root = known ?? root(path, query), !share.opens(root) { return Words.closed }
        return whyNot(needs, share)
    }

    static func whyNot(_ needs: PCLevel, _ share: PCShare) -> String? {
        if share.level >= needs { return nil }
        switch share.level {
        case .add: return Words.adds
        case .look: return Words.looks
        default: return Words.closed
        }
    }

    enum Words {
        static let looks = "On this iPhone, this PC may only look and copy."
        static let adds = "On this iPhone, this PC may look, copy and add. What is there already stays as it is."
        static let closed = "This iPhone doesn’t open this place for this PC."
    }
}

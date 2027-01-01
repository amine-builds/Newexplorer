import Combine
import Foundation

// Build 85, My devices: what a PC and this iPhone tell each other about themselves. Only between two that trust each other, only
// while the page is open, and never a user name, a serial number, the name of a drive or of a network, or an address. Nothing of it
// goes into the log.

/// What a PC says of itself (`GET /_nx/v1/device`). Each field is checked for itself, and what doesn't fit is left out.
struct PCDetails: Codable, Equatable, Sendable {
    struct Drive: Codable, Equatable, Sendable, Identifiable {
        var letter: String
        var free: Int64
        var total: Int64
        /// Windows is on it.
        var windows: Bool
        /// The shared folder is on it.
        var shared: Bool
        var id: String { letter }

        var title: String {
            let words = [windows ? "Windows" : nil, shared ? "shared" : nil].compactMap { $0 }
            return "\(letter):" + (words.isEmpty ? "" : " " + words.joined(separator: ", "))
        }
        /// 0 to 1, for the bar.
        var used: Double { total > 0 ? min(1, max(0, Double(total - free) / Double(total))) : 0 }
    }
    struct Battery: Codable, Equatable, Sendable {
        var percent: Int
        var charging: Bool
        var plugged: Bool
        var words: String { "\(percent) %" + (charging ? ", charging" : plugged ? ", plugged in" : "") }
    }

    var laptop = false
    var maker: String?
    var model: String?
    var os: String?
    var osVersion: String?
    var processor: String?
    var memoryGB: Int?
    var drives: [Drive] = []
    var battery: Battery?
    /// "usb", "wifi", "cable" (a network cable) or "other", and the speed that Windows says for it.
    var link: String?
    var mbps: Int?
    var companion: String?
    /// Build 87: the keys that the SSH server of Windows shows to everybody who connects, as fingerprints. So an SFTP server is known as this PC.
    var sshKeys: [String]?
    /// Build 86: goes to the trusted PC (`TrustedPCs.heard`) and isn't written down here, because an address may be in it.
    var away: PCAway?

    private enum CodingKeys: String, CodingKey {
        case laptop, maker, model, os, osVersion, processor, memoryGB, drives, battery, link, mbps, companion, sshKeys
    }

    /// The whole answer is small. A longer one isn't read.
    static let mostBytes = 16 * 1024

    init?(_ data: Data) {
        guard data.count <= Self.mostBytes, let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        laptop = o["kind"] as? String == "laptop"
        maker = Self.text(o["maker"], 40)
        model = Self.text(o["model"], 60)
        os = Self.text(o["os"], 40)
        osVersion = Self.text(o["os_version"], 12)
        processor = Self.text(o["processor"], 60)
        memoryGB = Self.number(o["memory_gb"], 1...4096).map(Int.init)
        companion = Self.text(o["companion"], 32)
        away = PCAway(o["away"])
        sshKeys = (o["ssh_keys"] as? [Any])?.prefix(8).compactMap { Self.text($0, 60) }.filter { $0.hasPrefix("SHA256:") }
        var seen = Set<String>()
        for d in (o["drives"] as? [[String: Any]] ?? []).prefix(26) {
            guard let letter = d["letter"] as? String, letter.count == 1, letter.allSatisfy({ $0.isASCII && $0.isUppercase }),
                  let total = Self.number(d["total"], 1...(1 << 60)), let free = Self.number(d["free"], 0...total),
                  seen.insert(letter).inserted else { continue }
            drives.append(Drive(letter: letter, free: free, total: total, windows: d["windows"] as? Bool ?? false, shared: d["shared"] as? Bool ?? false))
        }
        if let b = o["battery"] as? [String: Any], let percent = Self.number(b["percent"], 0...100) {
            battery = Battery(percent: Int(percent), charging: b["charging"] as? Bool ?? false, plugged: b["plugged"] as? Bool ?? false)
        }
        if let l = o["link"] as? [String: Any] {
            link = ["usb", "wifi", "cable", "other"].first { $0 == l["kind"] as? String }
            mbps = Self.number(l["mbps"], 1...1_000_000).map(Int.init)
        }
    }

    /// "MSI Katana GF66", without the maker twice.
    var modelWords: String? {
        switch (maker, model) {
        case let (maker?, model?): return model.lowercased().hasPrefix(maker.lowercased()) ? model : "\(maker) \(model)"
        case let (one, other): return one ?? other
        }
    }
    var windowsWords: String? {
        guard let os else { return osVersion }
        return osVersion.map { "\(os), \($0)" } ?? os
    }
    /// The drive that the short line in the list is about: the one with the shared folder.
    var mainDrive: Drive? { drives.first(where: \.shared) ?? drives.first(where: \.windows) ?? drives.first }

    private static func text(_ value: Any?, _ most: Int) -> String? {
        guard let raw = value as? String else { return nil }
        let words = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
            .split(separator: " ").joined(separator: " ")
        return words.isEmpty ? nil : String(words.prefix(most))
    }
    private static func number(_ value: Any?, _ range: ClosedRange<Int64>) -> Int64? {
        guard let n = value as? NSNumber, let whole = Int64(exactly: n.doubleValue.rounded()), range.contains(whole) else { return nil }
        return whole
    }
}

/// What this iPhone says of itself to a trusted PC (`GET /_nx_usb/device`).
struct PhoneDetails: Equatable, Sendable {
    var model: String
    var os: String
    var app: String
    var free: Int64
    var total: Int64
    var memory: UInt64
    /// Nil when iOS doesn't say.
    var battery: Int?
    var charging: Bool
    /// Only when iOS says that the iPhone is too hot.
    var hot: Bool
    /// The places that this PC may see, by the words of the server's own list, and how many folders besides.
    var shares: [String]
    var folders: Int

    static let places = ["photos", "app_files", "on_my_iphone", "icloud_drive"]

    /// `system` and `maker` stand there so that a phone of another kind can answer the same way later.
    var json: [String: Any] {
        var out: [String: Any] = ["system": "ios", "maker": "Apple", "model": model, "os": os, "app": app, "hot": hot,
                                  "shares": Self.places.filter(shares.contains), "folders": max(0, folders)]
        if free >= 0 { out["free"] = free }
        if total > 0 { out["total"] = total }
        if memory > 0 { out["memory"] = memory }
        if let battery, (0...100).contains(battery) { out["battery"] = battery; out["charging"] = charging }
        return out
    }
}

/// How the app writes sizes and times on the pages of a device.
enum DeviceWords {
    /// Drives and iPhones are sold in steps of 1000, and Windows' own numbers would look like a loss here.
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .decimal)
    }
    static func space(_ drive: PCDetails.Drive) -> String { "\(size(drive.free)) of \(size(drive.total)) free" }

    /// "today, 18:40", "yesterday, 18:40", "12 Nov, 18:40", with the clock and the order that the iPhone uses.
    static func time(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days == 0 { return "today, " + clock }
        if days == 1 { return "yesterday, " + clock }
        let day = calendar.component(.year, from: date) == calendar.component(.year, from: now)
            ? date.formatted(.dateTime.day().month(.abbreviated)) : date.formatted(.dateTime.day().month(.abbreviated).year())
        return day + ", " + clock
    }
}

/// Build 86: a pane keeps its folder when the PC doesn't answer any more, so an open folder alone doesn't say that the PC is here. Here stands
/// for each PC and way whether the last request had an answer. The cable knows by itself when it is out.
final class PCAnswers: @unchecked Sendable {
    static let shared = PCAnswers()
    /// So often an answer is passed on, for "Last seen".
    static let pause: TimeInterval = 15

    private struct One { var answered: TimeInterval?, told: TimeInterval?, isSilent = false }
    private let lock = NSLock()
    private var ways: [String: One] = [:]

    private func name(_ pc: String?, _ link: CompanionLink) -> String? { link == .usb ? nil : CompanionPeer.normalized(pc).map { link.rawValue + $0 } }

    /// The PC has answered. `isNews`: it was silent. `isDue`: it is time to write down that it was here.
    func heard(_ pc: String?, over link: CompanionLink, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (isNews: Bool, isDue: Bool) {
        guard let name = name(pc, link) else { return (false, false) }
        return lock.withLock {
            var one = ways[name] ?? One()
            let news = one.isSilent, due = news || one.told.map { now - $0 >= Self.pause } ?? true
            one.answered = now
            one.isSilent = false
            if due { one.told = now }
            ways[name] = one
            return (news, due)
        }
    }

    /// A request that began then had no answer. True: that is news. Not when the PC has answered another one since.
    func noAnswer(_ pc: String?, over link: CompanionLink, since began: TimeInterval) -> Bool {
        guard let name = name(pc, link) else { return false }
        return lock.withLock {
            var one = ways[name] ?? One()
            guard !one.isSilent, one.answered.map({ $0 < began }) ?? true else { return false }
            one.isSilent = true
            ways[name] = one
            return true
        }
    }

    func isSilent(_ pc: String?, over link: CompanionLink) -> Bool { name(pc, link).map { name in lock.withLock { ways[name]?.isSilent ?? false } } ?? false }

    /// Nobody was there. A line that breaks in the middle isn't enough: the next request shows it.
    static func isNoAnswer(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff].contains(code)
    }
}

/// The last that was seen of each trusted PC, so that its page also has something to show while the PC isn't there. By its certificate,
/// so a new address changes nothing. It goes when the PC is removed.
@MainActor
final class PCPages: ObservableObject {
    struct Page: Codable, Equatable {
        var seen: Date?
        /// "usb" or "wifi".
        var way: String?
        var details: PCDetails?
        /// When the details were read.
        var at: Date?
    }
    static let shared = PCPages()
    nonisolated static let key = "pcPages.v1"

    private let defaults: UserDefaults
    @Published private(set) var pages: [String: Page]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pages = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Page].self, from: $0) } ?? [:]
    }

    func page(_ fingerprint: String?) -> Page { fingerprint.flatMap { pages[$0] } ?? Page() }

    /// The PC is here. It is asked every few seconds, so it is written down only when the way changes, and else once a minute.
    func here(_ fingerprint: String, way: String, now: Date = Date()) {
        var page = pages[fingerprint] ?? Page()
        let news = page.way != way || page.seen == nil
        guard news || now.timeIntervalSince(page.seen ?? .distantPast) >= 60 else { return }
        page.seen = now
        page.way = way
        pages[fingerprint] = page
        save()
    }

    func took(_ details: PCDetails, of fingerprint: String, now: Date = Date()) {
        var page = pages[fingerprint] ?? Page()
        page.details = details
        page.at = now
        pages[fingerprint] = page
        save()
    }

    /// Only those that are still saved.
    func keep(_ fingerprints: Set<String>) {
        let left = pages.filter { fingerprints.contains($0.key) }
        if left.count != pages.count { pages = left; save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(pages) { defaults.set(data, forKey: Self.key) }
    }
}

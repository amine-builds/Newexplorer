import Foundation

/// Build 80 (NX080-06 f): how long a piece of a copy may go without news before it is given up and asked for again.
/// On slow Wi-Fi (under 1 MB/s) 4 connections × 4 MiB needed about 20 s, so with the fixed 12 s every piece timed out,
/// was sent again, and no speed test could count. From about 4 MB/s it stays at 12 s, as before.
enum NXPieceTimeout {
    static let floor: TimeInterval = 12
    static let ceiling: TimeInterval = 60
    /// A copy's own speed counts once this much has gone through, in this long.
    static let measuredBytes: Int64 = 1 << 20
    static let measuredSeconds: TimeInterval = 2

    /// `base = no speed known ? 12 : clamp(3 × piece bytes × connections ÷ speed, 12 … 60)`, then
    /// `min(60, base × 2^(try − 1))`. Only a slow link (a base above 12 s) waits longer on later tries, so a copy at
    /// normal speed keeps the fixed 12 s of before on every try.
    static func seconds(pieceBytes: Int64, connections: Int, speed: Double?, attempt: Int) -> TimeInterval {
        guard let speed, speed > 0 else { return floor }
        let base = min(max(3 * Double(max(pieceBytes, 0)) * Double(max(connections, 1)) / speed, floor), ceiling)
        guard base > floor else { return floor }
        return min(ceiling, base * pow(2, Double(max(attempt, 1) - 1)))
    }

    /// The copy's own speed in bytes per second, once 1 MiB and 2 s have passed since its first byte.
    static func speed(of meter: TransferMeter, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        guard let first = meter.byteTimes.first else { return nil }
        let bytes = meter.transferredBytes
        let elapsed = now - first
        guard bytes >= measuredBytes, elapsed >= measuredSeconds else { return nil }
        return Double(bytes) / elapsed
    }

    // MARK: The last speed with each PC and route, since the app started

    private final class Speeds: @unchecked Sendable {
        let lock = NSLock()
        var byKey: [String: Double] = [:]
    }
    private static let speeds = Speeds()

    static func key(peer: String?, route: String) -> String? {
        guard let peer, !peer.isEmpty else { return nil }
        return peer + "|" + route
    }

    static func remember(_ speed: Double, for key: String?) {
        guard let key, speed > 0 else { return }
        speeds.lock.withLock { speeds.byKey[key] = speed }
    }

    /// Build 80 (R1-08): a copy that has ended keeps its speed for this PC and route, if it counts (1 MiB, 2 s) and the
    /// route is still the one it started on.
    static func keep(_ meter: TransferMeter?, startKey: String?, endKey: String?,
                     now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let meter, let startKey, startKey == endKey, let own = speed(of: meter, now: now) else { return }
        remember(own, for: startKey)
    }

    static func last(for key: String?) -> Double? {
        guard let key else { return nil }
        return speeds.lock.withLock { speeds.byKey[key] }
    }

    static func forget(peer: String?) {
        guard let normalized = CompanionPeer.normalized(peer) else { return }
        let prefix = normalized + "|"
        speeds.lock.withLock {
            speeds.byKey = speeds.byKey.filter { !$0.key.hasPrefix(prefix) }
        }
    }
}

/// Build 83 (section 4, rule 5): persists the last transfer speed per Companion PC id, route (`usb` / `wifi`),
/// and direction (`to_pc` / `to_iphone`) with its date across app launches. Never stores a PC name, and only
/// records copies of at least 32 MB and 2 seconds (never `on_pc` copies).
final class NXRouteSpeeds: @unchecked Sendable {
    enum Direction: String, Codable, Sendable {
        case toPC = "to_pc"
        case toIPhone = "to_iphone"

        var opposite: Direction { self == .toPC ? .toIPhone : .toPC }
    }

    struct Record: Codable, Equatable, Sendable {
        let peerID: String
        let route: String
        let direction: Direction
        let bytesPerSecond: Double
        let date: Date
    }

    static let shared = NXRouteSpeeds()
    static let storageKey = "nxRouteSpeeds.v1"
    static let minBytes: Int64 = 32_000_000
    static let minSeconds: TimeInterval = 2

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var records: [String: Record]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
            self.records = decoded
        } else {
            self.records = [:]
        }
    }

    private static func mapKey(peerID: String, route: String, direction: Direction) -> String {
        "\(peerID)|\(route)|\(direction.rawValue)"
    }

    func record(peerID: String?, route: CompanionLink, direction: Direction,
                bytes: Int64, seconds: TimeInterval, now: Date = Date()) {
        guard let id = CompanionPeer.normalized(peerID),
              bytes >= Self.minBytes,
              seconds >= Self.minSeconds else { return }
        let speed = Double(bytes) / seconds
        guard speed.isFinite, speed > 0 else { return }
        let routeWord = route.rawValue
        let k = Self.mapKey(peerID: id, route: routeWord, direction: direction)
        let entry = Record(peerID: id, route: routeWord, direction: direction, bytesPerSecond: speed, date: now)
        lock.withLock {
            records[k] = entry
            persistLocked()
        }
    }

    func speed(peerID: String?, route: CompanionLink, direction: Direction) -> Record? {
        guard let id = CompanionPeer.normalized(peerID) else { return nil }
        let k = Self.mapKey(peerID: id, route: route.rawValue, direction: direction)
        return lock.withLock { records[k] }
    }

    /// Last known cable (`usb`) speed for this PC: same direction first, else the opposite direction.
    func cableSpeed(peerID: String?, direction: Direction) -> Double? {
        guard let id = CompanionPeer.normalized(peerID) else { return nil }
        return lock.withLock {
            let same = records[Self.mapKey(peerID: id, route: CompanionLink.usb.rawValue, direction: direction)]
            if let same, same.bytesPerSecond.isFinite, same.bytesPerSecond > 0 {
                return same.bytesPerSecond
            }
            let other = records[Self.mapKey(peerID: id, route: CompanionLink.usb.rawValue, direction: direction.opposite)]
            if let other, other.bytesPerSecond.isFinite, other.bytesPerSecond > 0 {
                return other.bytesPerSecond
            }
            return nil
        }
    }

    func forget(peerID: String?) {
        guard let id = CompanionPeer.normalized(peerID) else { return }
        NXPieceTimeout.forget(peer: id)
        lock.withLock {
            let before = records.count
            records = records.filter { $0.value.peerID != id }
            if records.count != before {
                persistLocked()
            }
        }
    }

    private func persistLocked() {
        if records.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

/// Build 83 (section 4): computes the non-flickering "With the cable: about …" line shown under the speed
/// in `TransferBar` when copying over Wi-Fi to/from a Companion whose cable speed is known and >= 3x faster.
struct NXCableEstimate: Equatable {
    static let minMeasuredSeconds: TimeInterval = 10
    static let showRemainingThreshold: TimeInterval = 120
    static let hideRemainingThreshold: TimeInterval = 60
    static let minSpeedRatio: Double = 3

    private(set) var visible = false

    mutating func reset() {
        visible = false
    }

    mutating func update(way: TransferWay?, missingBytes: Int64?, currentSpeed: Double?,
                         measuredSeconds: TimeInterval, cableSpeed: Double?) -> String? {
        guard way == .wifi,
              let missing = missingBytes, missing > 0,
              let cable = cableSpeed, cable.isFinite, cable > 0 else {
            visible = false
            return nil
        }
        let remaining: TimeInterval? = currentSpeed.flatMap {
            ($0.isFinite && $0 > 0) ? Double(missing) / $0 : nil
        }
        if !visible {
            guard measuredSeconds >= Self.minMeasuredSeconds,
                  let cur = currentSpeed, cur.isFinite, cur > 0,
                  let rem = remaining, rem > Self.showRemainingThreshold,
                  cable >= cur * Self.minSpeedRatio else {
                return nil
            }
            visible = true
        } else if let rem = remaining, rem < Self.hideRemainingThreshold {
            visible = false
            return nil
        }
        let cableSeconds = Double(missing) / cable
        guard cableSeconds.isFinite, cableSeconds >= 0 else {
            visible = false
            return nil
        }
        return "With the cable: about " + Self.durationText(cableSeconds)
    }

    /// Rounded to 10 seconds under 10 minutes; rounded to whole minutes from 10 minutes on.
    static func durationText(_ seconds: TimeInterval) -> String {
        if seconds >= 600 {
            let mins = max(10, Int((seconds / 60).rounded()))
            if mins >= 60 {
                let h = mins / 60
                let m = mins % 60
                return m == 0 ? "\(h) h" : "\(h) h \(m) min"
            }
            return "\(mins) min"
        }
        let rounded = max(10, Int((seconds / 10).rounded()) * 10)
        if rounded >= 600 {
            return "\(rounded / 60) min"
        }
        if rounded >= 60 {
            let m = rounded / 60
            let s = rounded % 60
            return s == 0 ? "\(m) min" : "\(m) min \(s) s"
        }
        return "\(rounded) s"
    }
}

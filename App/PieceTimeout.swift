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
}

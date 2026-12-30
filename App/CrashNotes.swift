import Foundation

/// Build 85: one line for each report that iOS gives about a crash, a freeze or too much work: its kind, signal and numbers, the day,
/// the version, and the first places as program and offset. The PC's report could only say how many there were. Offsets of this app
/// become names of functions on the computer that built it.
enum NXCrashNotes {
    static let maxFrames = 12

    private static let lists: [(key: String, kind: String)] = [
        ("crashDiagnostics", "crash"), ("hangDiagnostics", "freeze"),
        ("cpuExceptionDiagnostics", "processor"), ("diskWriteExceptionDiagnostics", "disk"),
    ]

    /// The lines of one saved report of iOS (`MXDiagnosticPayload` as JSON). Only numbers, fixed words and names of programs.
    static func rows(_ report: Data) -> [[String: Any]] {
        guard let payload = (try? JSONSerialization.jsonObject(with: report)) as? [String: Any] else { return [] }
        let day = day(payload["timeStampEnd"]) ?? day(payload["timeStampBegin"])
        return lists.flatMap { list in
            (payload[list.key] as? [[String: Any]] ?? []).map { item in
                let facts = item["diagnosticMetaData"] as? [String: Any] ?? [:]
                var row: [String: Any] = ["kind": list.kind]
                for (from, to) in [("signal", "signal"), ("exceptionType", "exception"), ("exceptionCode", "exception_code")] {
                    if let number = (facts[from] as? NSNumber)?.int64Value { row[to] = number }
                }
                if let code = (facts["terminationReason"] as? String).flatMap(endCode) { row["reason_code"] = code }
                if let time = (facts["hangDuration"] ?? facts["totalCPUTime"]).flatMap(milliseconds) { row["duration_ms"] = time }
                if let build = facts["appBuildVersion"].flatMap(whole) { row["app_build"] = build }
                if let day { row["day"] = day }
                let frames = frames(item["callStackTree"])
                if !frames.isEmpty { row["frames"] = frames }
                return row
            }
        }
    }

    /// "2026-12-24 22:59:00 +0000" is 20261224.
    static func day(_ value: Any?) -> Int? {
        guard let text = value as? String else { return nil }
        let digits = text.prefix(10).filter(\.isNumber)
        guard digits.count == 8, let day = Int(digits), (20_200_101...21_001_231).contains(day) else { return nil }
        return day
    }

    /// "Namespace SIGNAL, Code 5 Trace/BPT trap: 5" or "Namespace SPRINGBOARD, Code 0x8badf00d": only the number.
    static func endCode(_ text: String) -> Int64? {
        guard let found = text.range(of: "Code ") else { return nil }
        let word = text[found.upperBound...].prefix { $0.isHexDigit || $0 == "x" }
        if word.hasPrefix("0x") { return Int64(word.dropFirst(2), radix: 16) }
        return Int64(word.prefix { $0.isNumber })
    }

    /// iOS writes "3.2 sec", and a number with another unit in other versions.
    static func milliseconds(_ value: Any) -> Int64? {
        guard let text = value as? String else { return nil }
        let parts = text.split(separator: " ")
        guard let first = parts.first, let number = Double(first.replacingOccurrences(of: ",", with: ".")), number.isFinite, number >= 0,
              number < 1_000_000 else { return nil }
        let unit = parts.count > 1 ? parts[1].lowercased() : "sec"
        return Int64((unit.hasPrefix("ms") || unit.hasPrefix("milli") ? number : number * 1000).rounded())
    }

    private static func whole(_ value: Any) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        return (value as? String).flatMap { Int($0) }
    }

    /// The thread that iOS holds responsible, from the place where it stopped: "Newexplorer+123456".
    static func frames(_ tree: Any?) -> [String] {
        guard let stacks = (tree as? [String: Any])?["callStacks"] as? [[String: Any]],
              let stack = stacks.first(where: { ($0["threadAttributed"] as? NSNumber)?.boolValue == true }) ?? stacks.first else { return [] }
        var out: [String] = []
        // Of a freeze iOS gives a tree with counts; the way with the most of them is the one that took the time.
        func heaviest(_ value: Any?) -> [String: Any]? {
            (value as? [[String: Any]])?.max { count($0) < count($1) }
        }
        func count(_ frame: [String: Any]) -> Int { (frame["sampleCount"] as? NSNumber)?.intValue ?? 0 }
        var next = heaviest(stack["callStackRootFrames"])
        while let frame = next, out.count < maxFrames {
            if let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber)?.int64Value, offset >= 0 {
                out.append(program(frame["binaryName"] as? String ?? "") + "+\(offset)")
            }
            next = heaviest(frame["subFrames"])
        }
        return out
    }

    /// The name of a program or a library of iOS, letters, digits, `.`, `_` and `-` only.
    static func program(_ name: String) -> String {
        let kept = String(name.unicodeScalars.prefix(48).map { scalar -> Character in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", ".", "_", "-": return Character(scalar)
            default: return "_"
            }
        })
        return kept.isEmpty ? "unknown" : kept
    }
}

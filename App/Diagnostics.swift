import Foundation

/// A bounded, local record of transitions. Only constant labels and numeric values are accepted.
/// User text, free-form errors, server addresses and filenames never enter the recorder.
final class NXDiagnostics: @unchecked Sendable {
    static let shared = NXDiagnostics()
    @TaskLocal static var operation = ""
    /// Build 75 (B74-7): `Task.detached` drops task-local values, so events from file work done off the
    /// caller's task lost their operation ID. This starts the detached task with the caller's ID.
    static func detached<T: Sendable>(priority: TaskPriority? = nil,
                                      _ body: @escaping @Sendable () throws -> T) -> Task<T, Error> {
        let id = operation
        return Task.detached(priority: priority) { try $operation.withValue(id) { try body() } }
    }
    static func newID() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    static func validID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }

    private let queue = DispatchQueue(label: "NewExplorer.Diagnostics", qos: .utility)
    private let slots = DispatchSemaphore(value: 256)
    private let lock = NSLock()
    private var lost = 0
    private var seq: Int64 = 0
    private let start = ProcessInfo.processInfo.systemUptime
    private let dir: URL
    private let limit: Int
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
    init(directory: URL? = nil, limit: Int = 512 * 1024) {
        dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Diagnostics", isDirectory: true)
        self.limit = limit
    }
    private var active: URL { dir.appendingPathComponent("recent.jsonl") }
    private var previous: URL { dir.appendingPathComponent("previous.jsonl") }

    func event(_ stage: StaticString, id: String = NXDiagnostics.operation, bytes: Int64 = -1,
               total: Int64 = -1, item: Int = 0, code: Int = 0, elapsed: Double = 0) {
        guard slots.wait(timeout: .now()) == .success else {
            lock.withLock { lost += 1 }
            return
        }
        let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
        let uptime = Int64((ProcessInfo.processInfo.systemUptime - start) * 1000)
        queue.async { [self] in
            defer { slots.signal() }
            seq += 1
            let row: [String: Any] = [
                "schema": 72, "component": "iphone", "build": build, "utc_ms": timestamp, "uptime_ms": uptime,
                "pid": ProcessInfo.processInfo.processIdentifier, "seq": seq, "dropped": lock.withLock { lost },
                "operation": Self.validID(id) ? id : "", "stage": stage.description, "bytes": bytes,
                "total": total, "item": item, "code": code, "elapsed_ms": Int64(elapsed * 1000)
            ]
            do {
                var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
                data.append(10)
                let fm = FileManager.default
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let length = (try? active.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if length + data.count > limit {
                    if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
                    try fm.moveItem(at: active, to: previous)
                }
                if !fm.fileExists(atPath: active.path) { try data.write(to: active, options: .atomic) }
                else {
                    let file = try FileHandle(forWritingTo: active)
                    defer { try? file.close() }
                    _ = try file.seekToEnd()
                    try file.write(contentsOf: data)
                }
            } catch { lock.withLock { lost += 1 } }
        }
    }

    /// Build 74: the saved records (previous then recent), one JSON object per line. Empty when nothing is saved.
    func records() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    var output = Data()
                    for url in [previous, active] where FileManager.default.fileExists(atPath: url.path) {
                        let data = try Data(contentsOf: url)
                        for line in data.split(separator: 10) {
                            guard (try? JSONSerialization.jsonObject(with: Data(line))) != nil else { continue }
                            output.append(contentsOf: line)
                            output.append(10)
                        }
                    }
                    continuation.resume(returning: output)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func export() async throws -> URL {
        let output = try await records()
        guard !output.isEmpty else { throw CocoaError(.fileReadUnknown) }
        let url = dir.appendingPathComponent("NewExplorer-iPhone-Diagnostics.jsonl")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try output.write(to: url, options: .atomic)
        return url
    }
}

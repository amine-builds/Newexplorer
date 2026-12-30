import CryptoKit
import AVFoundation
import Darwin
import Foundation
import Photos
import Security
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - USB Sharing Settings

struct USBSharePolicy: Sendable {
    var sharePhotos: Bool
    var shareAppFiles: Bool
    var shareOnMyIPhone: Bool
    var shareICloudDrive: Bool
}

@MainActor
final class USBSettings: ObservableObject {
    static let shared = USBSettings()
    nonisolated static let photosKey = "usbSharePhotos.v1"
    nonisolated static let appFilesKey = "usbShareAppFiles.v1"
    nonisolated static let onMyIPhoneKey = "usbShareOnMyIPhone.v1"
    nonisolated static let iCloudKey = "usbShareICloudDrive.v1"
    nonisolated static let automaticUSBKey = "usbAutomaticStart.v1"
    nonisolated static let wifiLinkKey = "usbWiFiLink.v1"
    nonisolated static let wifiLinkServerKey = "usbWiFiLinkServer.v1"

    private let defaults: UserDefaults

    @Published var automaticUSB: Bool { didSet { defaults.set(automaticUSB, forKey: Self.automaticUSBKey) } }
    @Published var sharePhotos: Bool { didSet { defaults.set(sharePhotos, forKey: Self.photosKey) } }
    @Published var shareAppFiles: Bool { didSet { defaults.set(shareAppFiles, forKey: Self.appFilesKey) } }
    @Published var shareOnMyIPhone: Bool { didSet { defaults.set(shareOnMyIPhone, forKey: Self.onMyIPhoneKey) } }
    @Published var shareICloudDrive: Bool { didSet { defaults.set(shareICloudDrive, forKey: Self.iCloudKey) } }
    /// The Wi-Fi link to a trusted PC (build 58: started by itself, no switch). Off each time the app
    /// starts, so nothing connects until it is turned on.
    @Published var wifiLink: Bool
    /// The saved Companion (its `SavedWebDAVServer.id`) the Wi-Fi link goes to.
    @Published var wifiLinkServerID: String { didSet { defaults.set(wifiLinkServerID, forKey: Self.wifiLinkServerKey) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        automaticUSB = defaults.object(forKey: Self.automaticUSBKey) as? Bool ?? true
        sharePhotos = defaults.object(forKey: Self.photosKey) as? Bool ?? true
        shareAppFiles = defaults.object(forKey: Self.appFilesKey) as? Bool ?? true
        shareOnMyIPhone = defaults.object(forKey: Self.onMyIPhoneKey) as? Bool ?? true
        shareICloudDrive = defaults.object(forKey: Self.iCloudKey) as? Bool ?? true
        wifiLink = false
        defaults.removeObject(forKey: Self.wifiLinkKey)
        wifiLinkServerID = defaults.string(forKey: Self.wifiLinkServerKey) ?? ""
    }

    nonisolated static func currentPolicy(defaults: UserDefaults = .standard) -> USBSharePolicy {
        USBSharePolicy(
            sharePhotos: defaults.object(forKey: photosKey) as? Bool ?? true,
            shareAppFiles: defaults.object(forKey: appFilesKey) as? Bool ?? true,
            shareOnMyIPhone: defaults.object(forKey: onMyIPhoneKey) as? Bool ?? true,
            shareICloudDrive: defaults.object(forKey: iCloudKey) as? Bool ?? true
        )
    }
}

// MARK: - Dedicated OS Thread Async Bridge Helpers (NEVER call from GCD or Swift Cooperative Pool)

private final class USBResultBox<T>: @unchecked Sendable {
    var value: T?
}

private final class USBAsyncClosure<T>: @unchecked Sendable {
    let run: () async -> T
    init(_ run: @escaping () async -> T) { self.run = run }
}

private final class USBThrowingAsyncClosure<T>: @unchecked Sendable {
    let run: () async throws -> T
    init(_ run: @escaping () async throws -> T) { self.run = run }
}

private func usbRunAsyncBlocking<T>(_ work: @escaping () async -> T) -> T {
    let box = USBResultBox<T>()
    let closure = USBAsyncClosure(work)
    let sem = DispatchSemaphore(value: 0)
    Task {
        box.value = await closure.run()
        sem.signal()
    }
    sem.wait()
    return box.value!
}

private func usbRunThrowingAsyncBlocking<T>(_ work: @escaping () async throws -> T) throws -> T {
    let box = USBResultBox<Result<T, Error>>()
    let closure = USBThrowingAsyncClosure(work)
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            box.value = .success(try await closure.run())
        } catch {
            box.value = .failure(error)
        }
        sem.signal()
    }
    sem.wait()
    return try box.value!.get()
}

// MARK: - Build 75 (NX075-06): video files for the PC's player

/// Videos the PC plays from the iPhone's Photos. A video Photos keeps on the iPhone, unedited, is served
/// from that file with nothing copied. Any other video is exported once and kept for the PC's next byte
/// ranges: at most 2 videos and 512 MiB, removed after 5 minutes unused, on a memory warning, or when a
/// newer export needs the room. A file being sent is never removed under it.
final class PhotoAssetExportCache: @unchecked Sendable {
    static let shared = PhotoAssetExportCache()
    static let maxFiles = 2
    static let maxBytes: Int64 = 512 * 1024 * 1024
    static let idleSeconds: TimeInterval = 300

    struct Lease {
        let key: String
        let url: URL
    }

    private struct Kept {
        let folder: URL?
        let url: URL
        let bytes: Int64
        var used: Date
        var leases: Int
    }

    private let lock = NSLock()
    /// One export at a time, so ranges asked for together wait for the same export.
    private let exportLock = NSLock()
    private var kept: [String: Kept] = [:]
    private var memoryWarning: NSObjectProtocol?

    private init() {
        memoryWarning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            self?.sweep(all: true)
        }
    }

    /// The video's file, held until `release`. `export` writes a copy into the folder it is given.
    func lease(_ asset: PHAsset, export: (URL) throws -> URL) throws -> Lease {
        let stamp = asset.modificationDate?.timeIntervalSince1970 ?? 0
        let key = "\(asset.localIdentifier)|\(stamp)"
        exportLock.lock()
        defer { exportLock.unlock() }
        sweep(all: false)
        if let hit = take(key) { return hit }
        if let resident = Self.residentFile(asset) {
            return keep(key, Kept(folder: nil, url: resident, bytes: 0, used: Date(), leases: 1))
        }
        let folder = try Files.workspace()
        Files.protectWorkspace(folder)
        do {
            let url = try export(folder)
            let bytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            return keep(key, Kept(folder: folder, url: url, bytes: bytes, used: Date(), leases: 1))
        } catch {
            Files.releaseWorkspace(folder)
            try? Files.fm.removeItem(at: folder)
            throw error
        }
    }

    func release(_ lease: Lease) {
        lock.lock()
        if var item = kept[lease.key] {
            item.leases = max(0, item.leases - 1)
            item.used = Date()
            kept[lease.key] = item
        }
        lock.unlock()
        sweep(all: false)
    }

    /// For the tests: how many videos are kept and their bytes on disk.
    var usage: (files: Int, bytes: Int64) {
        lock.lock(); defer { lock.unlock() }
        return (kept.count, kept.values.reduce(0) { $0 + $1.bytes })
    }

    private func take(_ key: String) -> Lease? {
        lock.lock(); defer { lock.unlock() }
        guard var item = kept[key], Files.fm.fileExists(atPath: item.url.path) else { return nil }
        item.leases += 1
        item.used = Date()
        kept[key] = item
        return Lease(key: key, url: item.url)
    }

    private func keep(_ key: String, _ item: Kept) -> Lease {
        lock.lock()
        kept[key] = item
        lock.unlock()
        sweep(all: false)
        return Lease(key: key, url: item.url)
    }

    /// Build 76 review (B76-17): every copy no PC is reading now, when trust in a PC ends.
    func dropUnused() { sweep(all: true) }

    /// Removes unused copies: all of them, or those idle too long and the oldest past the limits.
    private func sweep(all: Bool) {
        var removed: [Kept] = []
        lock.lock()
        let now = Date()
        for (key, item) in kept where item.leases == 0 && (all || now.timeIntervalSince(item.used) > Self.idleSeconds) {
            removed.append(item)
            kept.removeValue(forKey: key)
        }
        func over() -> Bool {
            kept.count > Self.maxFiles || kept.values.reduce(0) { $0 + $1.bytes } > Self.maxBytes
        }
        while over(), let oldest = kept.filter({ $0.value.leases == 0 }).min(by: { $0.value.used < $1.value.used }) {
            removed.append(oldest.value)
            kept.removeValue(forKey: oldest.key)
        }
        lock.unlock()
        for item in removed {
            guard let folder = item.folder else { continue }
            Files.releaseWorkspace(folder)
            try? Files.fm.removeItem(at: folder)
        }
    }

    /// The video's own file in Photos, when it is on the iPhone and not edited (Photos gives an edited or
    /// slow-motion video as a composition instead of a file).
    private static func residentFile(_ asset: PHAsset) -> URL? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = false
        options.version = .current
        options.deliveryMode = .highQualityFormat
        let found = USBResultBox<URL>()
        let done = DispatchSemaphore(value: 0)
        PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
            if let url = (avAsset as? AVURLAsset)?.url, url.isFileURL, Files.fm.isReadableFile(atPath: url.path) {
                found.value = url
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success else { return nil }
        return found.value
    }
}

// MARK: - POSIX Loopback Socket Primitives (127.0.0.1 only, never exposed to Wi-Fi)

private enum LoopbackSocket {
    static func bindAndListen(port: UInt16) throws -> (fd: Int32, actualPort: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        // Keep listener non-blocking so poll()+accept() exits immediately on stop().
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len)
            }
        }
        guard got == 0 else {
            let err = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        return (fd, UInt16(bigEndian: actual.sin_port))
    }

    static func configureAccepted(_ fd: Int32, timeoutSeconds: Int = 300) {
        // Darwin accept() inherits O_NONBLOCK from the listening socket; restore blocking mode.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 && (flags & O_NONBLOCK) != 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: max(0, timeoutSeconds), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func gracefulClose(_ fd: Int32) {
        Darwin.shutdown(fd, SHUT_WR)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var drain = [UInt8](repeating: 0, count: 512)
        let deadline = Date().addingTimeInterval(0.05)
        while Date() < deadline {
            let rc = Darwin.poll(&pfd, 1, 10)
            if rc <= 0 { break }
            if (pfd.revents & Int16(POLLIN)) != 0 {
                let n = Darwin.recv(fd, &drain, drain.count, 0)
                if n <= 0 { break }
            } else {
                break
            }
        }
        Darwin.close(fd)
    }

    static func writeAll(fd: Int32, bytes: UnsafeRawPointer, count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let n = Darwin.send(fd, bytes.advanced(by: sent), count - sent, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            sent += n
        }
        return true
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return writeAll(fd: fd, bytes: base, count: raw.count)
        }
    }

    static func isAlive(_ fd: Int32) -> Bool {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLERR | POLLHUP), revents: 0)
        let rc = Darwin.poll(&pfd, 1, 0)
        if rc < 0 { return false }
        if rc == 0 { return true }
        if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { return false }
        if (pfd.revents & Int16(POLLIN)) != 0 {
            var byte: UInt8 = 0
            let peek = Darwin.recv(fd, &byte, 1, MSG_PEEK)
            return peek > 0
        }
        return true
    }

    static func spliceBidirectional(_ a: Int32, _ b: Int32, onBeforeClose: (() -> Void)? = nil) {
        let done = DispatchSemaphore(value: 0)
        let copyOneWay: @Sendable (Int32, Int32) -> Void = { src, dst in
            let bufSize = 131_072
            let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
            defer { buf.deallocate() }
            var hadError = false
            while true {
                let n = Darwin.recv(src, buf, bufSize, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    hadError = true
                    break
                }
                if n == 0 { break }
                if !writeAll(fd: dst, bytes: buf, count: n) {
                    hadError = true
                    break
                }
            }
            Darwin.shutdown(dst, hadError ? SHUT_RDWR : SHUT_WR)
        }

        Thread.detachNewThread {
            copyOneWay(a, b)
            done.signal()
        }
        copyOneWay(b, a)
        done.wait()
        onBeforeClose?()
        Darwin.close(a)
        Darwin.close(b)
    }
}

// MARK: - Direction 2: Pooled Reverse USB Tunnel (iPhone -> Windows PC over usbmuxd)

struct USBPeerInfo: Sendable, Equatable {
    let pcName: String
    /// The PC's shared Wi-Fi password. Build 76 review (B76-03): alone it only lets this iPhone pair.
    let token: String
    /// The PC's certificate fingerprint (64 hex digits), so a paired iPhone uses its own grant. Nil from
    /// a Companion before the review fix, or one without HTTPS.
    var fingerprint: String? = nil
    /// A grant for this cable session, made by the PC while its window is unlocked with this iPhone's PIN.
    var session: String? = nil

    /// What opens the PC's shared folder over the cable: this iPhone's own grant for the PC, else the
    /// cable session, else the shared password (which the PC may take only for pairing).
    var shareToken: String {
        if let fp = fingerprint, let grant = TrustedPCGrants.shared.grant(for: fp) { return grant }
        return session ?? token
    }

    /// Reads the PC's first line: `NX-REV 1 <name, base64> <token>` (before the Build 76 review fix) or
    /// `NX-REV 2 <name, base64> <token> <fingerprint or -> <cable session or ->`. Nil when it's neither.
    static func parseGreeting(_ text: String) -> USBPeerInfo? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.first == "NX-REV",
              (parts.count == 4 && parts[1] == "1") || (parts.count == 6 && parts[1] == "2") else { return nil }
        let pcName: String
        if let decoded = Data(base64Encoded: parts[2]),
           let nameStr = String(data: decoded, encoding: .utf8),
           !nameStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pcName = nameStr
        } else {
            pcName = "Windows PC"
        }
        var info = USBPeerInfo(pcName: pcName, token: parts[3])
        if parts.count == 6 {
            let fp = TrustedPCs.normalized(parts[4])
            info.fingerprint = fp.isEmpty ? nil : fp
            info.session = TrustedPCGrants.valid(parts[5])
        }
        return info
    }
}

final class USBReverseTunnel: @unchecked Sendable {
    /// Build 84: each PC has its own entrance on this iPhone, with a port of its own.
    private final class Entrance {
        /// The PC's certificate, or its name when it has none.
        let pc: String
        let hasCertificate: Bool
        var peer: USBPeerInfo
        var listener: USBHTTPListener?
        var idle: [Int32] = []
        var active: Set<Int32> = []
        /// Requests that wait for a connection.
        var waiting = 0
        var usedAt = ProcessInfo.processInfo.systemUptime
        /// It makes room for another PC.
        var isGoing = false
        init(_ peer: USBPeerInfo) {
            self.peer = peer
            hasCertificate = peer.fingerprint != nil
            pc = Self.pc(peer)
        }
        static func pc(_ peer: USBPeerInfo) -> String { peer.fingerprint.map { "certificate " + $0 } ?? "name " + peer.pcName }
        var port: UInt16 { listener?.port ?? 0 }
        var isInUse: Bool { !idle.isEmpty || !active.isEmpty }
    }
    /// So many PCs with a certificate, and one without.
    static let mostPCs = 4
    /// The PC of each entrance there has been since the start of the app. Its port never becomes the entrance of another one.
    final class Ports: @unchecked Sendable {
        private let lock = NSLock()
        private var pcs: [UInt16: String] = [:]
        func give(_ port: UInt16, to pc: String) -> Bool {
            lock.withLock {
                if pcs[port] == nil { pcs[port] = pc }
                return pcs[port] == pc
            }
        }
    }
    private static let ports = Ports()

    private let condition = NSCondition()
    private var running = false
    private var reverse: USBHTTPListener?
    private var entrances: [Entrance] = []
    /// The PC on the cable now. Its entrance stays when the cable comes out.
    private var onCable: Entrance?
    private let onChange: @Sendable () -> Void
    /// The PC on the cable, how many of its connections wait, and the port of its entrance.
    private let onPeerChange: @Sendable (USBPeerInfo?, Int, UInt16) -> Void

    private(set) var reversePort: UInt16 = 0

    init(onChange: @escaping @Sendable () -> Void = {},
         onPeerChange: @escaping @Sendable (USBPeerInfo?, Int, UInt16) -> Void) {
        self.onChange = onChange
        self.onPeerChange = onPeerChange
    }

    var listening: Bool {
        guard reverse?.generation != nil else { return false }
        guard let entrance = condition.withLock({ onCable?.listener }) else { return true }
        return entrance.generation != nil
    }

    func checkListeners() {
        reverse?.checkSocket()
        for listener in condition.withLock({ entrances.compactMap(\.listener) }) { listener.checkSocket() }
    }

    func start(reversePort requestedPort: UInt16) throws {
        condition.withLock { running = true }
        do {
            let rev = try USBHTTPListener(port: requestedPort, role: .reverse, onChange: onChange) { [weak self] fd in
                guard let self else { Darwin.close(fd); return }
                self.handleIncomingReverse(fd)
            }
            reverse = rev
            reversePort = rev.port
        } catch {
            stop()
            throw error
        }
    }

    /// The certificate of the PC on the cable now; nil when there is none, or it has none.
    var peerFingerprint: String? { condition.withLock { onCable?.peer.fingerprint } }

    /// True when the PC has no live connection on the cable, neither waiting nor in use. `entrance`: the PC behind this port.
    /// Nil: the one on the cable now.
    func isOut(entrance port: UInt16? = nil) -> Bool {
        guard liveStandby(entrance: port) == 0 else { return false }
        return condition.withLock { find(port)?.isInUse != true }
    }

    /// Called with the lock held.
    private func find(_ port: UInt16?) -> Entrance? {
        guard let port else { return onCable }
        return entrances.first { $0.port == port && !$0.isGoing }
    }

    /// Build 75 review (FIX-01): how many waiting connections from the PC are still alive. Dead ones
    /// (the cable came out) are closed; with none left and none in use, the PC counts as gone.
    func liveStandby(entrance port: UInt16? = nil) -> Int {
        condition.lock()
        let dead = closeDead()
        let isGone = running && settleOnCable()
        let count = find(port)?.idle.count ?? 0
        let now = state()
        condition.unlock()
        for fd in dead { Darwin.close(fd) }
        if isGone || !dead.isEmpty { onPeerChange(now.peer, now.count, now.port) }
        return count
    }

    /// Takes the dead connections out of every entrance. Called with the lock held; the caller closes them.
    private func closeDead() -> [Int32] {
        var dead: [Int32] = []
        for entrance in entrances {
            entrance.idle.removeAll { fd in
                if LoopbackSocket.isAlive(fd) { return false }
                dead.append(fd)
                return true
            }
        }
        return dead
    }

    /// When the PC on the cable has no connection left, another one that still has some takes its place. Called with the lock held.
    /// True when that has changed something.
    private func settleOnCable() -> Bool {
        guard let before = onCable, !before.isInUse || before.isGoing else { return false }
        onCable = entrances.filter { $0.isInUse && !$0.isGoing }.max { $0.usedAt < $1.usedAt }
        return true
    }

    /// Called with the lock held.
    private func state() -> (peer: USBPeerInfo?, count: Int, port: UInt16) {
        (onCable?.peer, onCable?.idle.count ?? 0, onCable?.port ?? 0)
    }

    func stop() {
        condition.lock()
        running = false
        let all = entrances
        entrances = []
        onCable = nil
        condition.broadcast()
        condition.unlock()

        for entrance in all { close(entrance) }
        reverse?.stop()
        onPeerChange(nil, 0, 0)
    }

    /// Only after it is out of `entrances`, so nobody else takes a connection from it.
    private func close(_ entrance: Entrance) {
        let (idle, active) = condition.withLock { () -> ([Int32], Set<Int32>) in
            defer { entrance.idle = [] }
            return (entrance.idle, entrance.active)
        }
        for fd in active { Darwin.shutdown(fd, SHUT_RDWR) }
        for fd in idle { Darwin.close(fd) }
        entrance.listener?.stop()
    }

    private func handleIncomingReverse(_ fd: Int32) {
        LoopbackSocket.configureAccepted(fd, timeoutSeconds: 10)
        // Read 1-line greeting: "NX-REV 2 <pc_name_b64> <token> <fingerprint|-> <session|->\r\n" (or NX-REV 1)
        var line = Data()
        var byte: UInt8 = 0
        while line.count < 1024 {
            let n = Darwin.recv(fd, &byte, 1, 0)
            if n <= 0 {
                Darwin.close(fd)
                return
            }
            if byte == 0x0A { break }
            if byte != 0x0D { line.append(byte) }
        }
        guard let text = String(data: line, encoding: .utf8) else {
            Darwin.close(fd)
            return
        }
        guard let info = USBPeerInfo.parseGreeting(text) else {
            Darwin.close(fd)
            return
        }
        // Clear handshake timeout while sitting idle in standby pool; active timeout is applied on splice.
        LoopbackSocket.configureAccepted(fd, timeoutSeconds: 0)

        condition.lock()
        var left: [Entrance] = []
        var dropped: [Int32] = []
        var now = (peer: USBPeerInfo?.none, count: 0, port: UInt16(0))
        if let entrance = entrance(for: info, left: &left), running {
            dropped = closeDead()
            while entrance.idle.count >= 12 { dropped.append(entrance.idle.removeFirst()) }
            entrance.idle.append(fd)
            entrance.peer = info
            entrance.usedAt = ProcessInfo.processInfo.systemUptime
            onCable = entrance
            now = state()
            // Requests can wait at more than one entrance.
            condition.broadcast()
        } else {
            dropped.append(fd)
        }
        condition.unlock()

        for d in dropped { Darwin.close(d) }
        for entrance in left { close(entrance) }
        if now.count > 0 { onPeerChange(now.peer, now.count, now.port) }
    }

    /// The entrance of this PC, a new one the first time. For a PC too many the one goes that was unused the longest, after the requests
    /// that wait there have ended (`left`; the caller closes it). Called with the lock held, which it gives up while it waits for them.
    private func entrance(for info: USBPeerInfo, left: inout [Entrance]) -> Entrance? {
        let pc = Entrance.pc(info), hasCertificate = info.fingerprint != nil
        func there() -> Entrance? { entrances.first { $0.pc == pc && !$0.isGoing } }
        while true {
            // Another connection of the same PC may have come while this one waited.
            if let entrance = there() { return entrance }
            let others = entrances.filter { $0.hasCertificate == hasCertificate && !$0.isGoing }
            guard others.count >= (hasCertificate ? Self.mostPCs : 1),
                  let old = others.min(by: { ($0.isInUse ? 1 : 0, $0.usedAt) < ($1.isInUse ? 1 : 0, $1.usedAt) }) else { break }
            old.isGoing = true
            condition.broadcast()
            while old.waiting > 0 { condition.wait() }
            entrances.removeAll { $0 === old }
            if onCable === old { onCable = nil }
            left.append(old)
        }
        guard running else { return nil }
        let new = Entrance(info)
        for _ in 0..<5 where new.listener == nil {
            new.listener = try? USBHTTPListener(port: 0, role: .proxy, mayUse: { Self.ports.give($0, to: pc) }, onChange: onChange) { [weak self, weak new] fd in
                guard let self, let new else { Darwin.close(fd); return }
                self.handleLocalProxy(fd, at: new)
            }
        }
        guard new.listener != nil else { return nil }
        entrances.append(new)
        return new
    }

    private func popReverseConnection(at entrance: Entrance, waitSeconds: TimeInterval = 8.0) -> Int32? {
        let deadline = Date().addingTimeInterval(waitSeconds)
        while true {
            var candidate: Int32?
            var dead: [Int32] = []
            var shouldExit = false

            condition.lock()
            var isGone = false
            if !running || entrance.isGoing {
                shouldExit = true
            } else {
                dead = closeDead()
                if !entrance.idle.isEmpty { candidate = entrance.idle.removeFirst() }
                // Build 75 review (FIX-01): every waiting connection died and none is in use: the cable is out.
                if candidate == nil, !dead.isEmpty { isGone = settleOnCable() }
                if candidate == nil {
                    if Date() >= deadline {
                        shouldExit = true
                    } else if !isGone {
                        condition.wait(until: deadline)
                    }
                }
            }
            let now = state()
            condition.unlock()

            for d in dead { Darwin.close(d) }
            if isGone || candidate != nil { onPeerChange(now.peer, now.count, now.port) }
            if let fd = candidate {
                var goByte: UInt8 = 0x01
                if LoopbackSocket.writeAll(fd: fd, bytes: &goByte, count: 1) {
                    return fd
                }
                Darwin.close(fd)
                continue
            }
            if shouldExit { return nil }
        }
    }

    private func handleLocalProxy(_ localClient: Int32, at entrance: Entrance) {
        LoopbackSocket.configureAccepted(localClient, timeoutSeconds: 300)
        condition.withLock { entrance.waiting += 1 }
        let connection = popReverseConnection(at: entrance)
        if let connection { LoopbackSocket.configureAccepted(connection, timeoutSeconds: 300) }
        condition.lock()
        entrance.waiting -= 1
        let isServed = connection != nil && running && !entrance.isGoing
        if isServed, let connection {
            entrance.active.formUnion([localClient, connection])
            entrance.usedAt = ProcessInfo.processInfo.systemUptime
        }
        condition.broadcast()
        condition.unlock()
        guard isServed, let connection else {
            Darwin.close(localClient)
            if let connection { Darwin.close(connection) }
            return
        }

        LoopbackSocket.spliceBidirectional(localClient, connection) { [weak self] in
            guard let self else { return }
            self.condition.withLock {
                entrance.active.subtract([localClient, connection])
                entrance.usedAt = ProcessInfo.processInfo.systemUptime
            }
        }
    }
}

// MARK: - Direction 1: Loopback iPhone USB HTTP / Photos / Files / WebDAV Server (127.0.0.1:27889)

struct USBPaneFolderSnapshot: @unchecked Sendable {
    let id: String
    let title: String
    let url: URL
    let grant: FolderGrant
}

private struct ParsedHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let leftoverBody: Data

    func header(_ key: String) -> String? {
        headers[key.lowercased()]
    }

    var contentLength: Int64? {
        header("content-length").flatMap(Int64.init)
    }

    var isChunked: Bool {
        header("transfer-encoding")?.lowercased().contains("chunked") == true
    }
}

struct USBPCTransferBar: View {
    let snapshot: USBPCTransferSnapshot
    /// Build 79 (NX079-04): the save's own controls, for a PC that answers to them.
    var save: USBPCSaves.Row? = nil
    @ObservedObject private var bridge = USBBridgeService.shared
    /// What stands after the amounts: the phase or the end. Nil while bytes move, for the speed.
    private var words: String? {
        if let save { return save.line }
        return snapshot.open ? snapshot.phaseText : snapshot.state.capitalized
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label {
                    Text((snapshot.direction == "PC to iPhone" ? "PC to iPhone" : "Save to PC") + " · " + snapshot.name).lineLimit(1)
                } icon: {
                    Image(systemName: bridge.pcLinkIsWiFiOnly ? "wifi" : "cable.connector")
                        .foregroundStyle(Seaglass.accent)
                        .symbolEffect(.pulse, isActive: save?.awake ?? snapshot.active)
                }
                .font(.caption.weight(.semibold))
                if let save, save.canHide {
                    Spacer()
                    Button("Hide") { bridge.hidePCSave(save.id) }
                        .buttonStyle(.borderless).font(.caption)
                        .accessibilityIdentifier("pc-save-hide")
                } else if let save, save.canCancel || save.cancelling {
                    Spacer()
                    Button(role: .destructive) { bridge.cancelPCSave(save.id) } label: { Text("Cancel").redWord() }
                        .buttonStyle(.borderless).font(.caption)
                        .disabled(save.cancelling)
                        .accessibilityLabel("Cancel Save to PC")
                        .accessibilityIdentifier("pc-save-cancel")
                }
            }
            if let fraction = snapshot.fraction {
                ProgressView(value: fraction).tint(Seaglass.accent).animation(.linear(duration: 0.25), value: fraction)
            }
            else if snapshot.active { ProgressView().controlSize(.small) }
            let bytes = ByteCountFormatter.string(fromByteCount: snapshot.bytes, countStyle: .file)
            let total = snapshot.total.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
            let percent = snapshot.fraction.map { String(format: " · %.0f%%", $0 * 100) } ?? ""
            let speed = String(format: " · %.2f MB/s", Double(snapshot.speed) / 1_000_000)
            Text("\(snapshot.index)/\(snapshot.count) · \(bytes) / \(total)" + percent + (words.map { " · " + $0 } ?? speed))
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .seaglassSurface()
        .accessibilityIdentifier("usb-pc-transfer")
    }
}

// The upload receiver measures actual staged disk writes, not socket send-buffer progress.
private final class USBIncomingUpload: @unchecked Sendable {
    private let lock = NSLock()
    private let id: String
    private let name: String
    private let started: UInt64
    private let index: Int
    private let count: Int
    private let total: Int64?
    private let clock = ProcessInfo.processInfo.systemUptime
    private var bytes: Int64 = 0
    private var state = "copying"
    private var cancelled = false
    private var updateTime: TimeInterval = 0

    init?(query: [String: String], name: String, total: Int64?) {
        guard let id = query["job"], !id.isEmpty, id.count <= 128,
              let index = query["index"].flatMap(Int.init),
              let count = query["count"].flatMap(Int.init), index > 0, count >= index
        else { return nil }
        self.id = id
        self.name = String(name.prefix(512))
        self.index = index
        self.count = count
        self.total = total
        self.started = DispatchTime.now().uptimeNanoseconds
    }

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() -> Bool {
        lock.withLock {
            guard state == "copying" || state == "verifying" else { return false }
            cancelled = true
            return true
        }
    }
    func snapshot() -> USBPCTransferSnapshot {
        lock.withLock {
            let elapsed = max(0.25, ProcessInfo.processInfo.systemUptime - clock)
            return USBPCTransferSnapshot(query: [
                "id": id, "started": String(started), "name": name,
                "index": String(index), "count": String(count), "bytes": String(bytes),
                "total": total.map { String($0) } ?? "", "speed": String(Int64(Double(bytes) / elapsed)),
                "state": state, "direction": "PC to iPhone"
            ])!
        }
    }
    func advance(_ count: Int) -> Bool {
        lock.withLock {
            bytes += Int64(count)
            let now = ProcessInfo.processInfo.systemUptime
            guard now - updateTime >= 0.3 else { return false }
            updateTime = now
            return true
        }
    }
    func finish(success: Bool) {
        lock.withLock { state = success ? "done" : cancelled ? "cancelled" : "failed" }
    }
    /// Build 75 (NX075-08): every byte has arrived; the copy is being written to disk and checked.
    func verifying() {
        lock.withLock { if state == "copying" { state = "verifying" } }
    }
}

// How a staged upload from the PC ends when it can't be kept: a cancel from the PC is 409, a broken stream 400.
enum USBUploadOutcome {
    struct Failure: Equatable { let status: Int; let reason: String; let body: String }
    static func failure(cancelled: Bool, written: Bool, synced: Bool) -> Failure? {
        if cancelled { return Failure(status: 409, reason: "Conflict", body: "Upload cancelled.") }
        if !written || !synced { return Failure(status: 400, reason: "Bad Request", body: "Incomplete upload stream.") }
        return nil
    }
}

/// Build 74 (NX074-05): the PC sends the SHA-256 of the file it means to send. The iPhone publishes
/// the received copy only if it has exactly those bytes; otherwise the copy is discarded.
enum USBUploadDigest {
    static let header = "x-nx-sha256"

    /// A digest the PC sent, or nil when it sent none (an older Companion). A malformed one is refused.
    static func expected(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let clean = value.trimmingCharacters(in: .whitespaces).lowercased()
        guard clean.count == 64, clean.allSatisfy({ $0.isHexDigit }) else { throw ExplorerError("The PC sent a bad file check.") }
        return clean
    }

    static func sha256Hex(of url: URL, onProgress: () -> Void = {}) throws -> String {
        var hasher = SHA256()
        try Files.pieces(of: url) { piece in
            hasher.update(data: piece)
            onProgress()
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Nil when the staged copy may be published.
    static func failure(expected: String?, staged: URL, onProgress: () -> Void = {}) -> USBUploadOutcome.Failure? {
        guard let expected else { return nil }
        guard let actual = try? sha256Hex(of: staged, onProgress: onProgress), actual == expected else {
            return USBUploadOutcome.Failure(status: 422, reason: "Unprocessable Content",
                                            body: "The file changed or was damaged on the way, so the iPhone kept nothing.")
        }
        return nil
    }
}

/// Build 74 (NX074-06): names the exact bytes of an exported photo, so a resumed read on the PC
/// can tell whether the rest comes from the same export.
enum USBPhotoVersion {
    static func of(_ url: URL) throws -> String {
        String(try USBUploadDigest.sha256Hex(of: url).prefix(32))
    }
}

/// Build 75 (NX075-03): what `/_nx_usb/ping` and `/_nx_usb/caps` say about this iPhone.
enum USBPhoneIdentity {
    static func protectRootFile(_ entry: Entry, row: inout [String: Any],
                                stamp: (URL, Bool) throws -> String) throws {
        guard !entry.isFolder else { return }
        guard entry.placeRole == .rootItem, let url = entry.url else { throw LocalRevision.refused }
        row["scope"] = try stamp(url.deletingLastPathComponent(), true)
        row["version"] = try stamp(url, false)
    }

    static func payload(version: String, phoneID: String, epoch: String,
                        features: [String], asList: Bool) -> [String: Any] {
        var payload: [String: Any] = ["app": "NewExplorer", "version": version, "requires_pin": true,
                                      "server_epoch": epoch]
        if let name = CompanionBundle.checkedName(CompanionBundle.appName, version: version) { payload["build_name"] = name }
        if !phoneID.isEmpty { payload["phone_id"] = phoneID }
        payload["features"] = asList ? features as Any : features.joined(separator: ",") as Any
        return payload
    }
}

/// Build 76 (NX076-08): which authenticated requests count as the PC browsing this iPhone. The PIN check
/// (`/_nx_usb/roots`), capability probes, and transfer status are not browsing.
enum USBBrowsingActivity {
    static let quiet: Set<String> = ["/_nx_usb/ping", "/_nx_usb/caps", "/_nx_usb/roots", "/_nx_usb/transfer-status",
                                     "/_nx_usb/upload-status", "/_nx_usb/upload-cancel", "/_nx_usb/diagnostics",
                                     "/_nx_usb/device", "/_nx_usb/clipboard"]
    static func counts(path: String) -> Bool { !quiet.contains(path) }
}

/// A failed listen socket is replaceable. The server, accepted streams, upload
/// sessions, PIN and epoch outlive it. Only the accept thread closes or rebinds it.
final class USBHTTPListener: @unchecked Sendable {
    let port: UInt16
    private let lock = NSLock()
    private let stopped = DispatchSemaphore(value: 0)
    private let exited = DispatchSemaphore(value: 0)
    private var running = true
    private var serial = 1
    private var listening = true
    private var checking: Int?
    private var checkRequested = false
    // Diagnostic role codes. Interruptions add the reason in the units digit.
    enum Role: Int { case http, reverse, proxy }
    private let role: Role
    private let onChange: @Sendable () -> Void
    private let serve: @Sendable (Int32) -> Void

    var generation: Int? { lock.withLock { running && listening ? serial : nil } }

    init(port: UInt16, role: Role = .http, mayUse: (UInt16) -> Bool = { _ in true }, onChange: @escaping @Sendable () -> Void = {},
         serve: @escaping @Sendable (Int32) -> Void) throws {
        self.role = role
        self.onChange = onChange
        let socket = try LoopbackSocket.bindAndListen(port: port)
        guard mayUse(socket.actualPort) else {
            Darwin.close(socket.fd)
            throw ExplorerError("Port \(socket.actualPort) is in use.")
        }
        self.port = socket.actualPort
        self.serve = serve
        Thread.detachNewThread { [self] in supervise(socket.fd) }
        NXDiagnostics.shared.event("listener_started", code: role.rawValue)
    }

    func stop() {
        let wasRunning = lock.withLock { let old = running; running = false; return old }
        guard wasRunning else { return }
        stopped.signal()
        _ = exited.wait(timeout: .now() + 0.5)
    }

    /// A socket may still look open after sleep. Check the entire local HTTP
    /// path once, without credentials, caching, a shared cookie jar or a main-thread wait.
    func check(epoch: String) {
        let ticket = lock.withLock { () -> Int? in
            guard running, listening, checking != serial else { return nil }
            checking = serial
            return serial
        }
        guard let ticket else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        let url = URL(string: "http://127.0.0.1:\(port)/_nx_usb/ping")!
        session.dataTask(with: url) { [weak self] data, response, _ in
            guard let self else { return }
            let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = (response as? HTTPURLResponse)?.statusCode == 200 && body?["server_epoch"] as? String == epoch
            guard self.lock.withLock({
                guard self.checking == ticket else { return false }
                self.checking = nil
                return self.running && self.listening && self.serial == ticket
            }) else { return }
            if ok { NXDiagnostics.shared.event("listener_probe_ok") }
            else { self.invalidate(ticket) }
        }.resume()
        session.finishTasksAndInvalidate()
    }

    func invalidate(_ ticket: Int) {
        let changed = lock.withLock {
            guard running, listening, ticket == serial else { return false }
            listening = false
            return true
        }
        if changed {
            onChange()
            NXDiagnostics.shared.event("listener_probe_failed", code: role.rawValue)
        }
    }

    private func supervise(_ initial: Int32) {
        defer { exited.signal() }
        var fd = initial
        while true {
            let reason = acceptLoop(fd)
            let changed = lock.withLock {
                let wasListening = listening
                listening = false
                checkRequested = false
                return wasListening && running
            }
            if changed { onChange() }
            Darwin.close(fd)
            guard lock.withLock({ running }) else { return }
            NXDiagnostics.shared.event("listener_interrupted", code: 10 * role.rawValue + reason)
            var delay = 0.1
            repeat {
                if stopped.wait(timeout: .now() + delay) == .success { return }
                do {
                    fd = try LoopbackSocket.bindAndListen(port: port).fd
                    lock.withLock { serial &+= 1; listening = true }
                    onChange()
                    NXDiagnostics.shared.event("listener_restored", code: role.rawValue)
                    break
                } catch {
                    if delay == 0.1 { NXDiagnostics.shared.event("listener_bind_failed", code: role.rawValue) }
                    delay = min(5, delay * 2)
                }
            } while true
        }
    }

    /// Only the accept thread owns the probe descriptor. Match its exact
    /// loopback endpoint before dispatch so no probe consumes a standby stream.
    func checkSocket() {
        lock.withLock { if running && listening { checkRequested = true } }
    }

    private struct Probe {
        let fd: Int32
        let source: sockaddr_in
        let deadline = DispatchTime.now() + 2

        init?(port: UInt16) {
            let client = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard client >= 0 else { return nil }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
            addr.sin_port = port.bigEndian
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ok = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    guard fcntl(client, F_SETFL, O_NONBLOCK) == 0,
                          Darwin.connect(client, sa, size) == 0 || errno == EINPROGRESS else { return false }
                    return Darwin.getsockname(client, sa, &size) == 0
                }
            }
            guard ok else { Darwin.close(client); return nil }
            fd = client
            source = addr
        }
    }

    private func acceptLoop(_ fd: Int32) -> Int {
        var probe: Probe?
        defer { if let probe { Darwin.close(probe.fd) } }
        while generation != nil {
            if role != .http, probe == nil, lock.withLock({
                defer { checkRequested = false }
                return checkRequested
            }) {
                guard let attempt = Probe(port: port) else { return 4 }
                probe = attempt
            }
            if let probe, DispatchTime.now() >= probe.deadline { return 5 }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, 25)
            if rc == 0 { continue }
            if rc < 0 {
                if errno == EINTR { continue }
                return 1
            }
            if (pfd.revents & Int16(POLLNVAL | POLLERR | POLLHUP)) != 0 { return 2 }
            if (pfd.revents & Int16(POLLIN)) == 0 { continue }
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(fd, $0, &length) }
            }
            if client < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK || errno == ECONNABORTED { continue }
                return 3
            }
            if let pending = probe, pending.source.sin_port == peer.sin_port,
               pending.source.sin_addr.s_addr == peer.sin_addr.s_addr {
                Darwin.close(client)
                Darwin.close(pending.fd)
                probe = nil
                NXDiagnostics.shared.event("listener_probe_ok", code: role.rawValue)
                continue
            }
            Thread.detachNewThread { [serve] in serve(client) }
        }
        return 0
    }
}

private final class USBHTTPServer: @unchecked Sendable {
    private let uploadLock = NSLock()
    private var uploads: [String: USBIncomingUpload] = [:]
    /// Build 75 (NX075-04): uploads from the PC sent in pieces.
    private let resumable = USBResumableUploads()
    /// After this many different wrong PINs the iPhone makes a new PIN (the same wrong PIN sent again counts once).
    static let maxDifferentWrongPins = 10

    private let lock = NSLock()
    private var listener: USBHTTPListener?
    private var pin: String
    private var wrongPins = Set<String>()
    private let paneProvider: @MainActor () -> [USBPaneFolderSnapshot]
    private let onActivity: @Sendable () -> Void
    private let onPinRotated: @Sendable (String) -> Void
    private let onTransferStatus: @Sendable (USBPCTransferSnapshot) -> Void
    /// Build 79 (NX079-04): a report from a PC that reads the answer; it is answered on this thread.
    private let onSaveReport: @Sendable (USBPCTransferSnapshot) -> USBPCSaves.Reply

    var port: UInt16 { listener?.port ?? 0 }
    var listening: Bool { listener?.generation != nil }

    /// Build 75 (NX075-03): this iPhone's own id, the same one it sends over Wi-Fi (`X-NX-Phone-Id`).
    let phoneID: String
    /// Build 75 (NX075-03): new each time the server starts, so the PC knows an upload it began here is gone.
    let serverEpoch = UUID().uuidString
    /// Build 75: what this iPhone's server offers. Each Build 75 item adds its word when it is in place.
    /// Build 75: "resumable-switch" (NX075-05): an upload to this iPhone carries on over the cable or the Wi-Fi
    /// link from where it stopped, while the app keeps running (same server epoch).
    /// Build 75: "photo-preview" (NX075-07): `/_nx_usb/photos/preview` sends a screen-size picture of a library photo.
    /// Build 79: "save-control-v1" (NX079-04): a Save to PC can be cancelled here, and its Build 79 states are known.
    /// Build 80: "report-v1" (NX080-05): `GET /_nx_usb/diagnostics` gives the PC this iPhone's part of a report, the same
    /// bytes "Send report to PC" sends.
    /// Build 85: "device-v1": `GET /_nx_usb/device` says model, space and battery to a trusted PC. "clipboard-v1":
    /// `POST /_nx_usb/clipboard` brings a text from it.
    static let features: [String] = ["upload-v2", "resumable-switch", "photo-preview", USBPCSaves.feature, "report-v1", "device-v1", "clipboard-v1"]

    init(pin: String,
         phoneID: String = "",
         paneProvider: @escaping @MainActor () -> [USBPaneFolderSnapshot],
         onActivity: @escaping @Sendable () -> Void,
         onPinRotated: @escaping @Sendable (String) -> Void,
         onTransferStatus: @escaping @Sendable (USBPCTransferSnapshot) -> Void,
         onSaveReport: @escaping @Sendable (USBPCTransferSnapshot) -> USBPCSaves.Reply) {
        self.pin = pin
        self.phoneID = phoneID
        self.paneProvider = paneProvider
        self.onActivity = onActivity
        self.onPinRotated = onPinRotated
        self.onTransferStatus = onTransferStatus
        self.onSaveReport = onSaveReport
    }

    func updatePin(_ newPin: String) {
        lock.withLock {
            pin = newPin
            wrongPins.removeAll()
        }
    }

    /// Checks a PIN sent in a header. The tenth different wrong PIN replaces the PIN with a new one.
    private func pinMatches(_ supplied: String) -> Bool {
        // Build 58: a trusted PC sends its key in place of the PIN.
        if supplied.count >= 32, TrustedPCKeys.shared.matches(supplied) { return true }
        var rotated: String?
        let ok = lock.withLock { () -> Bool in
            if Self.constantTimeEqual(supplied, pin) { return true }
            wrongPins.insert(String(supplied.prefix(64)))
            if wrongPins.count >= Self.maxDifferentWrongPins {
                var fresh = USBBridgeService.generateSixDigitPin()
                while fresh == pin { fresh = USBBridgeService.generateSixDigitPin() }
                pin = fresh
                wrongPins.removeAll()
                rotated = fresh
            }
            return false
        }
        if let rotated { onPinRotated(rotated) }
        return ok
    }

    func start(port requestedPort: UInt16, onChange: @escaping @Sendable () -> Void) throws {
        listener = try USBHTTPListener(port: requestedPort, onChange: onChange) { [weak self] client in
            LoopbackSocket.configureAccepted(client, timeoutSeconds: 180)
            self?.handleClient(client)
            LoopbackSocket.gracefulClose(client)
        }
    }

    func stop() {
        listener?.stop()
        // Only an intentional stop ends the upload sessions.
        for session in resumable.drainAll() { finishResumable(session, success: false) }
    }

    func checkListener(expected: String? = nil) { listener?.check(epoch: expected ?? serverEpoch) }

    private func handleClient(_ fd: Int32) {
        guard let req = readRequestHeader(fd: fd) else { return }
        let operation = req.query["job"] ?? req.header("x-nx-operation") ?? ""
        NXDiagnostics.$operation.withValue(operation) { serve(fd, req: req) }
    }

    private func serve(_ fd: Int32, req: ParsedHTTPRequest) {

        // 1. Unauthenticated minimal health probe (reveals zero user data).
        // Build 75 (NX075-03): it also says which iPhone this is (a random id made by this app, on a server
        // that only listens on the iPhone itself) and what it offers. In the ping `features` is text, so
        // a Build 74 Companion's flat reader still finds the version; `/_nx_usb/caps` gives a list.
        if req.method == "GET" && (req.path == "/_nx_usb/ping" || req.path == "/_nx_usb/caps") {
            sendJSON(fd: fd, status: 200, object: USBPhoneIdentity.payload(
                version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0.85",
                phoneID: phoneID, epoch: serverEpoch, features: Self.features, asList: req.path == "/_nx_usb/caps"))
            return
        }

        // 2. Constant-time PIN authentication required for every other route. The PIN only travels in a
        // header (X-NX-Pin, Bearer, or as the password of WebDAV Basic sign-in), never in a link.
        let isDAV = req.path == "/dav" || req.path.hasPrefix("/dav/")
        guard let supplied = Self.suppliedPin(xNXPin: req.header("x-nx-pin"), authorization: req.header("authorization")),
              pinMatches(supplied) else {
            NXDiagnostics.shared.event("phone_auth_denied", code: 401)
            // WebDAV apps on the PC ask for a password when they see this challenge; the dashboard's own
            // requests get no challenge, so the browser doesn't show its sign-in box.
            let challenge = isDAV ? ["WWW-Authenticate": "Basic realm=\"NewExplorer iPhone (USB)\", charset=\"UTF-8\""] : [:]
            sendBytes(fd: fd, status: 401, reason: "Unauthorized", contentType: "text/plain; charset=utf-8",
                      data: Data("Invalid or missing pairing PIN.".utf8), extraHeaders: challenge)
            return
        }

        // Reject a stale download even before Companion's next capabilities poll.
        if let expected = req.query["server_epoch"], expected != serverEpoch {
            sendText(fd: fd, status: 409, reason: "Conflict", body: "The phone session changed. Refresh first.")
            return
        }

        // Build 76 (NX076-08): only real browsing counts as the PC browsing this iPhone, not the PIN check
        // (`/_nx_usb/roots` with no folder open yet is how the Companion checks a PIN) or status traffic.
        if USBBrowsingActivity.counts(path: req.path) { onActivity() }

        // 3. WebDAV over USB (`/dav` or `/dav/...`).
        if isDAV {
            handleWebDAV(fd: fd, req: req)
            return
        }

        // Build 75 (NX075-04): uploads sent in pieces.
        if req.path.hasPrefix("/_nx_usb/upload/") {
            handleResumableUpload(fd: fd, req: req)
            return
        }

        // 4. Structured USB REST API (`/_nx_usb/...`).
        switch (req.method, req.path) {
        case ("POST", "/_nx_usb/transfer-status"):
            guard let snapshot = USBPCTransferSnapshot(query: req.query) else {
                sendText(fd: fd, status: 400, reason: "Bad Request", body: "Invalid transfer snapshot.")
                return
            }
            if snapshot.control, snapshot.direction == "iPhone to PC" {
                sendJSON(fd: fd, status: 200, object: onSaveReport(snapshot).json)
                return
            }
            onTransferStatus(snapshot)
            sendJSON(fd: fd, status: 200, object: ["ok": true])
        case ("GET", "/_nx_usb/roots"):
            handleRoots(fd: fd)
        case ("GET", "/_nx_usb/photos/albums"):
            handlePhotoAlbums(fd: fd)
        case ("GET", "/_nx_usb/photos/items"):
            handlePhotoItems(fd: fd, req: req)
        case ("GET", "/_nx_usb/photos/thumb"):
            handlePhotoThumb(fd: fd, req: req)
        case ("GET", "/_nx_usb/photos/preview"):
            handlePhotoPreview(fd: fd, req: req)
        case ("GET", "/_nx_usb/photos/download"), ("HEAD", "/_nx_usb/photos/download"):
            handlePhotoDownload(fd: fd, req: req, headOnly: req.method == "HEAD")
        case ("GET", "/_nx_usb/files/check"):
            handleFileCheck(fd: fd, req: req)
        case ("GET", "/_nx_usb/files/list"):
            handleFilesList(fd: fd, req: req)
        case ("GET", "/_nx_usb/diagnostics"):
            // Build 80 (NX080-05): behind the same PIN or key as `/_nx_usb/files/list`, checked above.
            guard let body = usbRunAsyncBlocking({ await NXReportSource.shared.body() }) else {
                sendText(fd: fd, status: 503, reason: "Service Unavailable", body: "The report isn't ready yet.")
                return
            }
            sendBytes(fd: fd, status: 200, reason: "OK", contentType: "application/x-ndjson; charset=utf-8", data: body)
        case ("GET", "/_nx_usb/device"), ("POST", "/_nx_usb/clipboard"):
            // Build 85: only for a PC that both sides trust. The PIN isn't enough.
            guard let pc = TrustedPCKeys.shared.owner(of: supplied) else {
                sendJSON(fd: fd, status: 403, object: ["error": "not_trusted"])
                return
            }
            if req.method == "GET" { handleDevice(fd: fd) } else { handleText(fd: fd, req: req, from: pc) }
        case ("GET", "/_nx_usb/files/search"):
            handleFilesSearch(fd: fd, req: req)
        case ("GET", "/_nx_usb/files/download"), ("HEAD", "/_nx_usb/files/download"):
            handleFilesDownload(fd: fd, req: req, headOnly: req.method == "HEAD")
        case ("GET", "/_nx_usb/upload-status"):
            guard let id = req.query["job"], let job = uploadLock.withLock({ uploads[id] }) else {
                sendJSON(fd: fd, status: 200, object: ["state": "idle"])
                return
            }
            let s = job.snapshot()
            var payload: [String: Any] = ["id":s.id,"name":s.name,"index":s.index,"count":s.count,"bytes":s.bytes,"speed":s.speed,"state":s.state,"direction":s.direction,"cancel_requested":job.isCancelled]
            if let total = s.total { payload["total"] = total } else { payload["total"] = NSNull() }
            sendJSON(fd: fd, status: 200, object: payload)
        case ("POST", "/_nx_usb/upload-cancel"):
            let ok = req.query["job"].flatMap { id in uploadLock.withLock { uploads[id] } }?.cancel() ?? false
            sendJSON(fd: fd, status: ok ? 200 : 409, object: ["ok":ok])
        case ("PUT", "/_nx_usb/files/upload"):
            handleFilesUpload(fd: fd, req: req)
        case ("POST", "/_nx_usb/files/mkdir"):
            handleFilesMkdir(fd: fd, req: req)
        case ("POST", "/_nx_usb/files/rename"):
            handleFilesRename(fd: fd, req: req)
        case ("DELETE", "/_nx_usb/files/item"):
            handleFilesDelete(fd: fd, req: req)
        default:
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Not Found")
        }
    }

    // MARK: Build 85: details of this iPhone, and text from a trusted PC

    private func handleDevice(fd: Int32) {
        let roots = availableRoots()
        let shares = roots.map(\.id).filter(PhoneDetails.places.contains)
        let details = usbRunAsyncBlocking { await PhoneDetails(NXDeviceFacts.collect(), shares: shares, folders: roots.count - shares.count) }
        sendJSON(fd: fd, status: 200, object: details.json)
    }

    /// The text goes straight to the page that shows it. Nothing of it is written down.
    private func handleText(fd: Int32, req: ParsedHTTPRequest, from pc: String) {
        guard let length = req.contentLength, length >= 0, !req.isChunked else {
            sendJSON(fd: fd, status: 400, object: ["error": "no_length"])
            return
        }
        guard length <= Int64(PassedText.mostBytes) else {
            sendJSON(fd: fd, status: 413, object: ["error": PassedText.Wrong.tooLong.rawValue])
            return
        }
        guard let body = readSmallBody(fd: fd, req: req, length: Int(length)) else { return }
        guard let id = PassedText.number(req.header(PassedText.header)) else {
            sendJSON(fd: fd, status: 400, object: ["error": "no_number"])
            return
        }
        guard let text = String(data: body, encoding: .utf8), PassedText.check(text) == nil else {
            let wrong = String(data: body, encoding: .utf8).flatMap(PassedText.check) ?? .empty
            sendJSON(fd: fd, status: wrong == .tooLong ? 413 : 400, object: ["error": wrong.rawValue])
            return
        }
        usbRunAsyncBlocking { await MainActor.run { _ = TextsFromPCs.shared.receive(id, text: text, from: pc) } }
        sendJSON(fd: fd, status: 200, object: ["ok": true])
    }

    /// A body that fits in memory, whole or not at all.
    private func readSmallBody(fd: Int32, req: ParsedHTTPRequest, length: Int) -> Data? {
        var body = Data(req.leftoverBody.prefix(length))
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while body.count < length {
            let n = Darwin.recv(fd, &buffer, min(buffer.count, length - body.count), 0)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            body.append(contentsOf: buffer[0..<n])
        }
        return body
    }

    // MARK: Roots & Path Resolution

    private enum ResolvedRoot {
        case folder(url: URL, grant: FolderGrant?, title: String)
        case place(Place, title: String)
    }

    private func availableRoots() -> [(id: String, title: String, isPhotos: Bool)] {
        let policy = USBSettings.currentPolicy()
        var out: [(String, String, Bool)] = []
        if policy.sharePhotos {
            let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if auth == .authorized || auth == .limited {
                out.append(("photos", "Photos", true))
            }
        }
        if policy.shareAppFiles {
            out.append(("app_files", "App files", false))
        }
        if policy.shareOnMyIPhone {
            out.append(("on_my_iphone", "On My iPhone", false))
        }
        if policy.shareICloudDrive {
            out.append(("icloud_drive", "iCloud Drive", false))
        }
        let provider = paneProvider
        let panes = usbRunAsyncBlocking { await MainActor.run { provider() } }
        for pane in panes {
            out.append((pane.id, pane.title, false))
        }
        return out
    }

    private func resolveRoot(_ rootID: String) -> ResolvedRoot? {
        let policy = USBSettings.currentPolicy()
        switch rootID {
        case "app_files":
            guard policy.shareAppFiles else { return nil }
            let docs = Location.documents
            try? Files.fm.createDirectory(at: docs, withIntermediateDirectories: true)
            return .folder(url: docs, grant: nil, title: "App files")
        case "on_my_iphone":
            guard policy.shareOnMyIPhone else { return nil }
            return .place(.onMyIPhone, title: "On My iPhone")
        case "icloud_drive":
            guard policy.shareICloudDrive else { return nil }
            return .place(.iCloudDrive, title: "iCloud Drive")
        default:
            let provider = paneProvider
            let panes = usbRunAsyncBlocking { await MainActor.run { provider() } }
            if let matched = panes.first(where: { $0.id == rootID }) {
                return .folder(url: matched.url, grant: matched.grant, title: matched.title)
            }
            return nil
        }
    }

    /// Resolves a jailed path inside a physical folder root (blocking traversal & escaping symlinks).
    private func resolveJailedLocal(rootURL: URL, logicalPath: String) throws -> (norm: String, url: URL) {
        let norm = try Self.normalizeLogicalPath(logicalPath)
        let canonRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        if norm == "/" { return ("/", canonRoot) }
        let parts = norm.split(separator: "/").map(String.init)
        var current = canonRoot
        for (idx, seg) in parts.enumerated() {
            let safe = try safeName(seg)
            let candidate = current.appendingPathComponent(safe)
            var isDir: ObjCBool = false
            if Files.fm.fileExists(atPath: candidate.path, isDirectory: &isDir) {
                if let vals = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
                    throw ExplorerError("Symbolic links cannot be accessed over USB.", why: .link)
                }
                let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
                let rootPrefix = canonRoot.path.hasSuffix("/") ? canonRoot.path : canonRoot.path + "/"
                guard resolved.path == canonRoot.path || resolved.path.hasPrefix(rootPrefix) else {
                    throw ExplorerError("Path escapes shared folder.")
                }
                current = resolved
            } else {
                for rest in parts[idx...] {
                    let s = try safeName(rest)
                    current = current.appendingPathComponent(s)
                }
                break
            }
        }
        return (norm, current)
    }

    /// Resolves a root + logical path into a physical URL + lifetime-holding FolderGrant (or Place root).
    private enum ResolvedTarget {
        case placeVirtualRoot(Place)
        case local(url: URL, keep: FolderGrant?, norm: String)
    }

    private func resolveTarget(rootID: String, logicalPath: String) throws -> ResolvedTarget {
        guard let root = resolveRoot(rootID) else {
            throw ExplorerError("Requested iPhone location is unavailable or disabled.")
        }
        let norm = try Self.normalizeLogicalPath(logicalPath)
        switch root {
        case let .folder(url, grant, _):
            let resolved = try resolveJailedLocal(rootURL: url, logicalPath: norm)
            return .local(url: resolved.url, keep: grant, norm: resolved.norm)
        case let .place(place, _):
            if norm == "/" {
                return .placeVirtualRoot(place)
            }
            let parts = norm.split(separator: "/").map(String.init)
            let topName = parts[0]
            let subRel = parts.count > 1 ? "/" + parts.dropFirst().joined(separator: "/") : "/"
            let entries = try usbRunThrowingAsyncBlocking { try await Places.shared.entries(for: place) }
            if let matched = entries.first(where: { $0.name == topName }) {
                if let loc = usbRunAsyncBlocking({ await MainActor.run { Places.shared.location(for: matched, in: place) } }),
                   case let .folder(grant, folderURL) = loc {
                    let resolved = try resolveJailedLocal(rootURL: folderURL, logicalPath: subRel)
                    return .local(url: resolved.url, keep: grant, norm: norm)
                }
            }
            // Fallback to top-level place root (e.g. creating a new file or folder at top of On My iPhone).
            if let topGrant = usbRunAsyncBlocking({ await MainActor.run { Places.shared.root(place) } }) {
                let resolved = try resolveJailedLocal(rootURL: topGrant.url, logicalPath: norm)
                return .local(url: resolved.url, keep: topGrant, norm: resolved.norm)
            }
            throw ExplorerError("Top-level folder of \(place.title) has not been granted in NewExplorer.", why: .noAccess)
        }
    }

    // MARK: REST API Handlers

    /// Build 79 (NX079-05): the place the PC opens when nobody has chosen one there yet: On My iPhone, once a folder was
    /// added to it, and nothing otherwise, so the PC starts with its first place as before. It is only where browsing
    /// starts; it opens no access, and files sent without a chosen folder still go to App files.
    private func startRoot() -> String? {
        guard USBSettings.currentPolicy().shareOnMyIPhone else { return nil }
        let added = usbRunAsyncBlocking { await MainActor.run { Places.shared.isAdded(.onMyIPhone) } }
        return added ? "on_my_iphone" : nil
    }

    private func handleRoots(fd: Int32) {
        let list = availableRoots(), start = startRoot()
        let jsonList: [[String: Any]] = list.map {
            var root: [String: Any] = ["id": $0.id, "title": $0.title, "is_photos": $0.isPhotos]
            if $0.id == start { root["start"] = true }
            return root
        }
        sendJSON(fd: fd, status: 200, object: ["roots": jsonList])
    }

    private func handlePhotoAlbums(fd: Int32) {
        let policy = USBSettings.currentPolicy()
        guard policy.sharePhotos else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Photos USB sharing is turned off in NewExplorer.")
            return
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Allow Photos access in NewExplorer first.")
            return
        }
        do {
            let entries = try usbRunThrowingAsyncBlocking { try await PhotosAccess.folders() }
            let albums: [[String: Any]] = entries.map { e in
                let shortID: String
                let builtin: Bool
                if e.id.hasPrefix("photos:album:") {
                    shortID = "album:" + String(e.id.dropFirst("photos:album:".count))
                    builtin = false
                } else {
                    shortID = String(e.id.dropFirst("photos:".count))
                    builtin = true
                }
                var dict: [String: Any] = ["id": shortID, "title": e.name, "builtin": builtin]
                if let note = e.note, let firstWord = note.split(separator: " ").first, let n = Int(firstWord) {
                    dict["count"] = n
                }
                return dict
            }
            sendJSON(fd: fd, status: 200, object: ["albums": albums])
        } catch {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: NXProblem.served(error))
        }
    }

    private func handlePhotoItems(fd: Int32, req: ParsedHTTPRequest) {
        let policy = USBSettings.currentPolicy()
        guard policy.sharePhotos else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Photos USB sharing is disabled.")
            return
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Photos access not authorized.")
            return
        }
        let albumParam = req.query["album"] ?? "all"
        let folder: PhotoFolder
        switch albumParam {
        case "all": folder = .all
        case "pictures": folder = .pictures
        case "videos": folder = .videos
        case "screenshots": folder = .screenshots
        case "others": folder = .others
        default:
            if albumParam.hasPrefix("album:") {
                folder = .album(id: String(albumParam.dropFirst("album:".count)), name: "Album")
            } else {
                folder = .all
            }
        }
        let offset = max(0, Int(req.query["offset"] ?? "0") ?? 0)
        let limit = max(1, min(Int(req.query["limit"] ?? "120") ?? 120, 400))
        let search = (req.query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = (req.query["kind"] ?? "all").lowercased()

        do {
            let allEntries = try usbRunThrowingAsyncBlocking { try await PhotosAccess.list(folder, limit: nil, oldestFirst: false) }
            var assetMap: [String: PHAsset] = [:]
            if kind != "all" {
                let allIDs = allEntries.map { $0.id }
                PHAsset.fetchAssets(withLocalIdentifiers: allIDs, options: nil).enumerateObjects { asset, _, _ in
                    assetMap[asset.localIdentifier] = asset
                }
            }
            let filtered = allEntries.filter { e in
                if !search.isEmpty && !e.name.localizedCaseInsensitiveContains(search) { return false }
                if kind == "photo" { return assetMap[e.id]?.mediaType != .video }
                if kind == "video" { return assetMap[e.id]?.mediaType == .video }
                return true
            }
            let total = filtered.count
            let start = min(offset, total)
            let end = min(start + limit, total)
            let slice = Array(filtered[start..<end])

            if assetMap.isEmpty && !slice.isEmpty {
                let ids = slice.map { $0.id }
                PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
                    assetMap[asset.localIdentifier] = asset
                }
            }

            let items: [[String: Any]] = slice.map { e in
                let asset = assetMap[e.id]
                let isVid = asset?.mediaType == .video
                var dict: [String: Any] = [
                    "id": e.id,
                    "name": e.name,
                    "is_video": isVid,
                ]
                if let d = e.date { dict["date"] = d.timeIntervalSince1970 }
                if let asset {
                    dict["width"] = asset.pixelWidth
                    dict["height"] = asset.pixelHeight
                    if isVid {
                        dict["duration"] = asset.duration
                    }
                }
                return dict
            }
            sendJSON(fd: fd, status: 200, object: [
                "total": total,
                "has_more": end < total,
                "items": items,
            ])
        } catch {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: NXProblem.served(error))
        }
    }

    /// A small JPEG of the photo. With `network` false, only what is saved on this iPhone is used.
    static func photoThumbJPEG(asset: PHAsset, size: Int, network: Bool, timeout: TimeInterval) -> Data? {
        photoJPEG(asset: asset, size: size, preview: false, network: network, timeout: timeout, alive: nil)
    }

    /// Build 75 (NX075-07): a screen-size JPEG of a library photo for the PC's viewer, never more than `side`
    /// pixels on its longer edge. Waiting stops early once `alive` says the PC left.
    static func photoPreviewJPEG(asset: PHAsset, side: Int, network: Bool, timeout: TimeInterval, alive: @escaping () -> Bool) -> Data? {
        photoJPEG(asset: asset, size: side, preview: true, network: network, timeout: timeout, alive: alive)
    }

    /// A picture of a library photo as JPEG: a square-filling thumbnail, or (`preview`) the whole photo fitted in
    /// `size` × `size`. A request that runs out of time, or whose PC left, is cancelled so Photos stops working on it.
    private static func photoJPEG(asset: PHAsset, size: Int, preview: Bool, network: Bool, timeout: TimeInterval,
                                  alive: (() -> Bool)?) -> Data? {
        let box = USBResultBox<Data>()
        let sem = DispatchSemaphore(value: 0)
        let resumed = USBOnceFlag()
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        // A preview must not come back larger than asked, so it is resized exactly.
        opts.resizeMode = preview ? .exact : .fast
        opts.isNetworkAccessAllowed = network
        opts.isSynchronous = false
        if preview { opts.version = .current }
        let requestID = PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: size, height: size),
            contentMode: preview ? .aspectFit : .aspectFill,
            options: opts
        ) { image, info in
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
            let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
            let hasError = info?[PHImageErrorKey] != nil
            if degraded && !cancelled && !hasError && network { return }
            guard resumed.claim() else { return }
            if preview, let image {
                box.value = Self.boundedJPEG(image, side: size, quality: 0.85)
            } else {
                box.value = image?.jpegData(compressionQuality: 0.78)
            }
            sem.signal()
        }
        let deadline = DispatchTime.now() + timeout
        var finished = false
        if let alive {
            // Build 75 (NX075-07): look at the PC every 100 ms, so a photo the window moved past isn't made.
            while DispatchTime.now() < deadline {
                if sem.wait(timeout: min(deadline, .now() + 0.1)) == .success { finished = true; break }
                if !alive() { break }
            }
        } else {
            finished = sem.wait(timeout: deadline) == .success
        }
        if !finished {
            if resumed.claim() {
                PHImageManager.default().cancelImageRequest(requestID)
                return nil
            }
            // The answer came just now and is being made into a JPEG.
            _ = sem.wait(timeout: .now() + 2)
        }
        return box.value
    }

    /// Build 75 (NX075-07): the picture as JPEG with its longer edge at most `side` pixels, drawn smaller if Photos
    /// sent it larger.
    static func boundedJPEG(_ image: UIImage, side: Int, quality: CGFloat) -> Data? {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(pixels.width, pixels.height)
        guard longest > CGFloat(side), longest > 0 else { return image.jpegData(compressionQuality: quality) }
        let factor = CGFloat(side) / longest
        let target = CGSize(width: max(1, (pixels.width * factor).rounded(.down)), height: max(1, (pixels.height * factor).rounded(.down)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let drawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return drawn.jpegData(compressionQuality: quality)
    }

    /// Build 75 (NX075-07): `GET /_nx_usb/photos/preview?id=…&max=2048`: a library photo fitted in `max` × `max`
    /// pixels (256 to 2048) as JPEG, for the PC's viewer. Photos makes it from what it keeps on this iPhone first,
    /// then from iCloud. When the PC closes the connection while it waits (the window moved on), the request is
    /// cancelled and nothing is sent. The photo itself is never changed.
    private func handlePhotoPreview(fd: Int32, req: ParsedHTTPRequest) {
        guard let assetID = req.query["id"], !assetID.isEmpty else {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: "Missing photo id.")
            return
        }
        let side = max(256, min(Int(req.query["max"] ?? "2048") ?? 2048, 2048))
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Photo not found.")
            return
        }
        guard asset.mediaType == .image else {
            sendText(fd: fd, status: 415, reason: "Unsupported Media Type", body: "Only photos have previews.")
            return
        }
        let alive: () -> Bool = { LoopbackSocket.isAlive(fd) }
        var jpeg = Self.photoPreviewJPEG(asset: asset, side: side, network: false, timeout: 10, alive: alive)
        if jpeg == nil, alive() {
            jpeg = Self.photoPreviewJPEG(asset: asset, side: side, network: true, timeout: 30, alive: alive)
        }
        guard alive() else {
            if !NXDiagnostics.operation.isEmpty { NXDiagnostics.shared.event("photo_preview_abandoned") }
            return
        }
        guard let jpeg else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Preview unavailable.")
            return
        }
        sendBytes(fd: fd, status: 200, reason: "OK", contentType: "image/jpeg", data: jpeg, extraHeaders: [
            "Cache-Control": "private, max-age=300",
        ])
    }

    private func handlePhotoThumb(fd: Int32, req: ParsedHTTPRequest) {
        guard let assetID = req.query["id"], !assetID.isEmpty else {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: "Missing photo id.")
            return
        }
        let size = max(64, min(Int(req.query["size"] ?? "320") ?? 320, 800))
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = result.firstObject else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Photo not found.")
            return
        }

        // Use the preview already saved on this iPhone first, so browsing doesn't download each
        // full photo from iCloud just to make a small picture. Only if there is none, ask iCloud.
        let jpeg = Self.photoThumbJPEG(asset: asset, size: size, network: false, timeout: 10)
            ?? Self.photoThumbJPEG(asset: asset, size: size, network: true, timeout: 30)
        guard let jpegData = jpeg else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Thumbnail unavailable.")
            return
        }
        sendBytes(fd: fd, status: 200, reason: "OK", contentType: "image/jpeg", data: jpegData, extraHeaders: [
            "Cache-Control": "private, max-age=300",
        ])
    }

    private func handlePhotoDownload(fd: Int32, req: ParsedHTTPRequest, headOnly: Bool) {
        guard let assetID = req.query["id"], !assetID.isEmpty else {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: "Missing photo id.")
            return
        }
        let format = (req.query["format"] ?? "original").lowercased()
        let asAttachment = req.query["download"] == "1"
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = fetched.firstObject else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Photo not found.")
            return
        }

        // Build 75 (NX075-06): a video the PC plays asks for many byte ranges. It is served from the file
        // Photos keeps on the iPhone, or exported once and kept for the next ranges, never once per range.
        if asset.mediaType == .video {
            do {
                let lease = try PhotoAssetExportCache.shared.lease(asset) { folder in
                    let entry = Entry(id: asset.localIdentifier, name: asset.localIdentifier, isFolder: false,
                                      bytes: nil, date: asset.creationDate, isPhoto: true)
                    if !NXDiagnostics.operation.isEmpty { NXDiagnostics.shared.event("photo_export") }
                    return try usbRunThrowingAsyncBlocking { try await PhotosAccess.export(entry, into: folder) }
                }
                defer { PhotoAssetExportCache.shared.release(lease) }
                var headers: [String: String] = [:]
                if req.header("x-nx-want-version") == "1" {
                    headers["X-NX-Version"] = try USBPhotoVersion.of(lease.url)
                }
                streamLocalFile(fd: fd, url: lease.url, req: req, headOnly: headOnly, asAttachment: asAttachment, extraHeaders: headers)
            } catch {
                sendText(fd: fd, status: 500, reason: "Internal Server Error", body: NXProblem.served(error))
            }
            return
        }

        do {
            let ws = try Files.workspace()
            Files.protectWorkspace(ws)
            defer {
                Files.releaseWorkspace(ws)
                try? Files.fm.removeItem(at: ws)
            }
            let entry = Entry(
                id: asset.localIdentifier,
                name: asset.localIdentifier,
                isFolder: false,
                bytes: nil,
                date: asset.creationDate,
                isPhoto: true
            )
            if !NXDiagnostics.operation.isEmpty { NXDiagnostics.shared.event("photo_export") }
            var fileURL = try usbRunThrowingAsyncBlocking { try await PhotosAccess.export(entry, into: ws) }
            if format == "jpeg",
               asset.mediaType == .image,
               let jpgName = PhotosAccess.jpegConvertedName(fileURL.lastPathComponent) {
                let jpgURL = ws.appendingPathComponent(jpgName)
                if (try? PhotosAccess.convertHEICToJPEG(fileURL, to: jpgURL)) != nil {
                    fileURL = jpgURL
                }
            }
            // Build 74 (NX074-06): each try exports the photo again, so the PC can ask which bytes it got
            // and never joins pieces of two different exports.
            var headers: [String: String] = [:]
            if req.header("x-nx-want-version") == "1" {
                headers["X-NX-Version"] = try USBPhotoVersion.of(fileURL)
            }
            streamLocalFile(fd: fd, url: fileURL, req: req, headOnly: headOnly, asAttachment: asAttachment, extraHeaders: headers)
        } catch {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: NXProblem.served(error))
        }
    }

    // Tokens are local to one running server. Reopening a pane on a different directory
    // or reconnecting to a different device invalidates the old UI's write authority.
    private let listingSalt = UUID().uuidString
    private func stamp(_ url: URL, folder: Bool = false) throws -> String {
        let file = url.standardizedFileURL
        let a = try Files.fm.attributesOfItem(atPath: file.path)
        guard let device = a[.systemNumber] as? NSNumber, let inode = a[.systemFileNumber] as? NSNumber,
              let type = a[.type] as? FileAttributeType, type != .typeSymbolicLink,
              !folder || type == .typeDirectory else { throw ExplorerError("Refresh this folder first.", why: .changed) }
        var data = "\(listingSalt)|\(device)|\(inode)|\(file.path)"
        if !folder {
            let time = (a[.modificationDate] as? Date)?.timeIntervalSince1970.bitPattern ?? 0
            data += "|\(time)|\((a[.size] as? NSNumber)?.uint64Value ?? 0)"
        }
        return SHA256.hash(data: Data(data.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func validateScope(_ req: ParsedHTTPRequest, target: URL) throws {
        try validateScope(query: req.query, target: target)
    }

    private func validateScope(query: [String: String], target: URL) throws {
        guard let scope = query["scope"] else { return } // legacy create or DAV
        var parent = target.deletingLastPathComponent()
        let depth = Int(query["depth"] ?? "0") ?? -1
        guard (0...128).contains(depth) else { throw ExplorerError("Invalid folder depth.") }
        for _ in 0..<depth { parent.deleteLastPathComponent() }
        guard try stamp(parent, folder: true) == scope else {
            throw ExplorerError("The destination changed. Refresh the iPhone folder.", why: .changed)
        }
    }

    private func handleFileCheck(fd: Int32, req: ParsedHTTPRequest) {
        do {
            let t = try resolveTarget(rootID: req.query["root"] ?? "", logicalPath: req.query["path"] ?? "")
            guard case let .local(url, keep, norm) = t, norm != "/" else { throw ExplorerError("Invalid destination.") }
            defer { withExtendedLifetime(keep) {} }
            try validateScope(req, target: url)
            var dir: ObjCBool = false
            let exists = Files.fm.fileExists(atPath: url.path, isDirectory: &dir)
            let size = (try? Files.fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
            let revision = exists ? try stamp(url) : ""
            var answer: [String: Any] = ["version": revision, "folder": dir.boolValue, "size": size]
            // Build 74: after a lost answer the PC asks whether the file it sent arrived whole.
            if req.query["digest"] == "1", exists, !dir.boolValue {
                answer["sha256"] = try USBUploadDigest.sha256Hex(of: url)
            }
            sendJSON(fd: fd, status: 200, object: answer)
        } catch { sendText(fd: fd, status: 409, reason: "Conflict", body: NXProblem.served(error)) }
    }

    private func handleFilesList(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            var scope = ""
            let rows: [[String: Any]]
            switch target {
            case let .placeVirtualRoot(place):
                let entries = try usbRunThrowingAsyncBlocking { try await Places.shared.entries(for: place) }
                rows = entries.filter { !HiddenNames.isLeftOut($0.name) }.compactMap { e in
                    var d: [String: Any] = [
                        "name": e.name,
                        "path": "/" + e.name,
                        "is_dir": e.isFolder,
                        "size": e.bytes ?? 0,
                        "in_cloud": e.inCloud,
                    ]
                    if let dt = e.date { d["mtime"] = dt.timeIntervalSince1970 }
                    if let note = e.note { d["note"] = note }
                    do { try USBPhoneIdentity.protectRootFile(e, row: &d, stamp: stamp) }
                    catch { return nil }
                    return d
                }
            case let .local(url, keep, norm):
                defer { withExtendedLifetime(keep) {} }
                scope = try stamp(url, folder: true)
                let items = try Files.read(url) { try Directory.localEntries($0) }
                rows = items.filter { !HiddenNames.isLeftOut($0.name) }.map { e in
                    let itemPath = norm == "/" ? "/" + e.name : norm + "/" + e.name
                    var d: [String: Any] = [
                        "name": e.name,
                        "path": itemPath,
                        "version": (try? stamp(url.appendingPathComponent(e.name))) ?? "",
                        "is_dir": e.isFolder,
                        "size": e.bytes ?? 0,
                        "in_cloud": e.inCloud,
                    ]
                    if let dt = e.date { d["mtime"] = dt.timeIntervalSince1970 }
                    return d
                }
            }
            sendJSON(fd: fd, status: 200, object: ["entries": rows, "scope": scope])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: NXProblem.served(error))
        }
    }

    private func handleFilesSearch(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        let query = (req.query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            sendJSON(fd: fd, status: 200, object: ["results": []])
            return
        }
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            var results: [[String: Any]] = []
            var queue: [(url: URL, rel: String, keep: FolderGrant?)] = []
            switch target {
            case let .placeVirtualRoot(place):
                let entries = try usbRunThrowingAsyncBlocking { try await Places.shared.entries(for: place) }
                for e in entries where !HiddenNames.isLeftOut(e.name) {
                    if e.name.localizedCaseInsensitiveContains(query) {
                        var d: [String: Any] = [
                            "name": e.name,
                            "path": "/" + e.name,
                            "is_dir": e.isFolder,
                            "size": e.bytes ?? 0,
                            "note": place.title,
                        ]
                        if let dt = e.date { d["mtime"] = dt.timeIntervalSince1970 }
                        do { try USBPhoneIdentity.protectRootFile(e, row: &d, stamp: stamp) }
                        catch { continue }
                        results.append(d)
                    }
                    if e.isFolder,
                       let loc = usbRunAsyncBlocking({ await MainActor.run { Places.shared.location(for: e, in: place) } }),
                       case let .folder(grant, url) = loc {
                        queue.append((url, "/" + e.name, grant))
                    }
                }
            case let .local(url, keep, norm):
                queue.append((url, norm, keep))
            }

            var visited = 0
            while !queue.isEmpty && visited < 1500 && results.count < 500 {
                let current = queue.removeFirst()
                visited += 1
                guard let items = try? Files.read(current.url, { try Directory.localEntries($0) }) else { continue }
                for item in items where !HiddenNames.isLeftOut(item.name) {
                    let childPath = current.rel == "/" ? "/" + item.name : current.rel + "/" + item.name
                    if item.name.localizedCaseInsensitiveContains(query) {
                        var d: [String: Any] = [
                            "name": item.name,
                            "path": childPath,
                            "scope": (try? stamp(current.url, folder: true)) ?? "",
                            "version": (try? stamp(current.url.appendingPathComponent(item.name))) ?? "",
                            "is_dir": item.isFolder,
                            "size": item.bytes ?? 0,
                            "note": current.rel,
                        ]
                        if let dt = item.date { d["mtime"] = dt.timeIntervalSince1970 }
                        results.append(d)
                        if results.count >= 500 { break }
                    }
                    if item.isFolder {
                        let childURL = current.url.appendingPathComponent(item.name)
                        if (try? childURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true {
                            queue.append((childURL, childPath, current.keep))
                        }
                    }
                }
            }
            sendJSON(fd: fd, status: 200, object: ["results": results])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: NXProblem.served(error))
        }
    }

    private func handleFilesDownload(fd: Int32, req: ParsedHTTPRequest, headOnly: Bool) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        let asAttachment = req.query["download"] == "1"
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            guard case let .local(url, keep, _) = target else {
                sendText(fd: fd, status: 400, reason: "Bad Request", body: "Cannot download a virtual root.")
                return
            }
            defer { withExtendedLifetime(keep) {} }
            do {
                if let expected = req.query["version"], !expected.isEmpty {
                    guard try stamp(url) == expected else { throw LocalRevision.refused }
                }
                try validateScope(req, target: url)
            } catch {
                var info = stat()
                if lstat(url.path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR) {
                    sendText(fd: fd, status: 404, reason: "Not Found", body: "File not found.")
                } else {
                    sendText(fd: fd, status: 409, reason: "Conflict", body: "The file or folder changed. Refresh first.")
                }
                return
            }
            // Build 75 (NX075-04): names this version of the file, so a Save to PC that broke goes on from
            // where it stopped only while the file is unchanged.
            var extra: [String: String] = [:]
            if req.header("x-nx-want-version") == "1", let version = try? stamp(url) { extra["X-NX-Version"] = version }
            withExtendedLifetime(keep) {
                streamLocalFile(fd: fd, url: url, req: req, headOnly: headOnly, asAttachment: asAttachment, extraHeaders: extra)
            }
        } catch {
            sendText(fd: fd, status: 404, reason: "Not Found", body: NXProblem.served(error))
        }
    }

    private func handleFilesUpload(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        let overwrite: Bool
        if let q = req.query["overwrite"] {
            overwrite = q == "1" || q.lowercased() == "true"
        } else {
            overwrite = req.header("overwrite")?.uppercased() != "F"
        }
        performStagedUpload(fd: fd, req: req, rootID: rootID, logicalPath: path, overwrite: overwrite)
    }

    private func performStagedUpload(fd: Int32, req: ParsedHTTPRequest, rootID: String, logicalPath: String, overwrite: Bool) {
        let upload = USBIncomingUpload(query: req.query, name: (logicalPath as NSString).lastPathComponent, total: req.contentLength)
        var success = false
        let operation = req.query["job"] ?? req.header("x-nx-operation") ?? ""
        let started = ProcessInfo.processInfo.systemUptime
        NXDiagnostics.shared.event("receive_start", id: operation, total: req.contentLength ?? -1)
        defer {
            NXDiagnostics.shared.event(success ? "receive_committed" : "receive_failed", id: operation,
                                       total: req.contentLength ?? -1, elapsed: ProcessInfo.processInfo.systemUptime - started)
        }
        if let upload, let id = req.query["job"] {
            let accepted = uploadLock.withLock {
                uploads = uploads.filter { $0.value.snapshot().active }
                guard uploads.isEmpty else { return false }
                uploads[id] = upload
                return true
            }
            guard accepted else {
                sendJSON(fd: fd, status: 409, object: ["error": "Another upload is active"])
                return
            }
            onTransferStatus(upload.snapshot())
        }
        defer {
            if let upload {
                upload.finish(success: success)
                onTransferStatus(upload.snapshot())
            }
        }
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: logicalPath)
            guard case let .local(destURL, keep, norm) = target, norm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Choose a target file path inside a writable folder.")
                return
            }
            defer { withExtendedLifetime(keep) {} }
            try validateScope(req, target: destURL)
            let parentDir = destURL.deletingLastPathComponent()
            var isDir: ObjCBool = false
            guard Files.fm.fileExists(atPath: parentDir.path, isDirectory: &isDir), isDir.boolValue else {
                sendText(fd: fd, status: 409, reason: "Conflict", body: "Parent folder does not exist.")
                return
            }
            var isFolder: ObjCBool = false
            let existed = Files.fm.fileExists(atPath: destURL.path, isDirectory: &isFolder)
            if isFolder.boolValue {
                sendText(fd: fd, status: 409, reason: "Conflict", body: "A file cannot replace a folder.")
                return
            }
            let approved = existed ? try stamp(destURL) : nil
            let expectedDigest = try USBUploadDigest.expected(req.header(USBUploadDigest.header))
            let dav = req.path.hasPrefix("/dav/")
            if existed && (!overwrite || (!dav && req.query["version"] != approved)) {
                sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "Destination file already exists.")
                return
            }

            if req.header("expect")?.lowercased().contains("100-continue") == true {
                _ = LoopbackSocket.writeAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
            }

            let stageURL = parentDir.appendingPathComponent(".NX-usb-\(UUID().uuidString)")
            let outFD = Darwin.open(stageURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard outFD >= 0 else {
                sendText(fd: fd, status: 500, reason: "Internal Server Error", body: "Could not create staged upload file.")
                return
            }
            let stillAllowed = Self.credentialCheck(req)
            let writeOk = streamRequestBodyToFD(clientFD: fd, req: req, outFD: outFD, onWrite: { count in
                if let upload, upload.advance(count) { onTransferStatus(upload.snapshot()) }
                return upload?.isCancelled != true && stillAllowed()
            })
            if writeOk, let upload {
                upload.verifying()
                onTransferStatus(upload.snapshot())
            }
            let syncOk = Darwin.fsync(outFD) == 0
            if !syncOk { NXDiagnostics.shared.event("receive_sync_failed", id: operation, code: Int(errno)) }
            Darwin.close(outFD)
            if let failure = USBUploadOutcome.failure(cancelled: upload?.isCancelled == true, written: writeOk, synced: syncOk)
                ?? USBUploadDigest.failure(expected: expectedDigest, staged: stageURL) {
                // Nothing is kept. A cancel from the PC is reported as a cancel, not as a broken upload.
                try? Files.fm.removeItem(at: stageURL)
                if failure.status == 422 { NXDiagnostics.shared.event("receive_digest_mismatch", id: operation) }
                sendText(fd: fd, status: failure.status, reason: failure.reason, body: failure.body)
                return
            }

            defer { try? Files.fm.removeItem(at: stageURL) }
            try validateScope(req, target: destURL)
            // Never promote permission for the original file to a different file or folder.
            var nowFolder: ObjCBool = false
            let stillExists = Files.fm.fileExists(atPath: destURL.path, isDirectory: &nowFolder)
            let current = stillExists ? try stamp(destURL) : nil
            guard !nowFolder.boolValue, current == approved, upload?.isCancelled != true, stillAllowed() else {
                sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "The destination changed or the transfer was cancelled.")
                return
            }
            if Files.fm.fileExists(atPath: destURL.path) {
                if !overwrite {
                    try? Files.fm.removeItem(at: stageURL)
                    sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "Destination file already exists.")
                    return
                }
                // Build 74 review: the same recorded replace as on this iPhone, so a crash between moving the
                // original aside and publishing the upload is finished or undone at the next launch.
                do {
                    try Files.place(stageURL, at: destURL, replacing: true)
                } catch {
                    try? Files.fm.removeItem(at: stageURL)
                    throw error
                }
            } else {
                try Files.fm.moveItem(at: stageURL, to: destURL)
            }

            success = true
            sendJSON(fd: fd, status: existed ? 200 : 201, object: ["ok": true, "path": norm])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: NXProblem.served(error))
        }
    }

    // MARK: Build 75 (NX075-04) uploads in pieces

    /// `POST /_nx_usb/upload/init`, `PUT /_nx_usb/upload/{id}?offset=`, `GET /_nx_usb/upload/{id}/status`,
    /// `POST /_nx_usb/upload/{id}/commit` and `DELETE /_nx_usb/upload/{id}`.
    private func handleResumableUpload(fd: Int32, req: ParsedHTTPRequest) {
        let rest = req.path.dropFirst("/_nx_usb/upload/".count).split(separator: "/", omittingEmptySubsequences: false)
        if req.method == "POST" && rest == ["init"] {
            resumableInit(fd: fd, req: req)
            return
        }
        guard let first = rest.first, USBResumableUploads.validID(String(first)) else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Not Found")
            return
        }
        let id = String(first)
        switch (req.method, rest.count == 2 ? String(rest[1]) : (rest.count == 1 ? "" : "?")) {
        case ("PUT", ""):
            resumableWrite(fd: fd, req: req, id: id)
        case ("GET", "status"):
            guard let status = resumable.status(id: id) else {
                sendText(fd: fd, status: 404, reason: "Not Found", body: "This iPhone has no such upload.")
                return
            }
            sendJSON(fd: fd, status: 200, object: status.json)
        case ("POST", "commit"):
            resumableCommit(fd: fd, req: req, id: id)
        case ("DELETE", ""):
            if let stopped = resumable.abort(id: id) {
                // Build 75 review (MED-04): the PC's cancel shows as Cancelled, not Failed.
                for case let progress as USBIncomingUpload in stopped.session.holds { _ = progress.cancel() }
                if stopped.closed { finishResumable(stopped.session, success: false) }
                sendJSON(fd: fd, status: 200, object: ["ok": true])
            } else {
                sendText(fd: fd, status: 404, reason: "Not Found", body: "This iPhone has no such upload.")
            }
        default:
            sendText(fd: fd, status: 404, reason: "Not Found", body: "Not Found")
        }
    }

    private func resumableInit(fd: Int32, req: ParsedHTTPRequest) {
        let path = req.query["path"] ?? "/"
        guard let size = req.query["size"].flatMap(Int64.init), size >= 0 else {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: "The upload needs its size.")
            return
        }
        let overwrite = req.query["overwrite"] == "1" || req.query["overwrite"]?.lowercased() == "true"
        do {
            let target = try resolveTarget(rootID: req.query["root"] ?? "app_files", logicalPath: path)
            guard case let .local(destURL, keep, norm) = target, norm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Choose a target file path inside a writable folder.")
                return
            }
            try validateScope(req, target: destURL)
            let parentDir = destURL.deletingLastPathComponent()
            var isDir: ObjCBool = false
            guard Files.fm.fileExists(atPath: parentDir.path, isDirectory: &isDir), isDir.boolValue else {
                sendText(fd: fd, status: 409, reason: "Conflict", body: "Parent folder does not exist.")
                return
            }
            var isFolder: ObjCBool = false
            let existed = Files.fm.fileExists(atPath: destURL.path, isDirectory: &isFolder)
            if isFolder.boolValue {
                sendText(fd: fd, status: 409, reason: "Conflict", body: "A file cannot replace a folder.")
                return
            }
            // The same approval as a whole-file upload: a replace names the version the user approved.
            let approved = existed ? try stamp(destURL) : nil
            if existed && (!overwrite || req.query["version"] != approved) {
                sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "Destination file already exists.")
                return
            }
            let id = UUID().uuidString
            let stageURL = parentDir.appendingPathComponent(".NX-usb-up-\(id)")
            let stageFD = Darwin.open(stageURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard stageFD >= 0 else {
                sendText(fd: fd, status: 500, reason: "Internal Server Error", body: "Could not create staged upload file.")
                return
            }
            Darwin.close(stageFD)
            var holds: [AnyObject] = []
            if let keep { holds.append(keep) }
            if let progress = USBIncomingUpload(query: req.query, name: (norm as NSString).lastPathComponent, total: size),
               let job = req.query["job"] {
                uploadLock.withLock {
                    uploads = uploads.filter { $0.value.snapshot().active }
                    uploads[job] = progress
                }
                onTransferStatus(progress.snapshot())
                holds.append(progress)
            }
            var kept = req.query
            kept["path"] = norm
            let session = USBResumableUploads.Session(id: id, stage: stageURL, destination: destURL, path: norm, size: size,
                                                      overwrite: overwrite, approved: approved, query: kept, holds: holds)
            let (opened, dropped) = resumable.open(session)
            for old in dropped { finishResumable(old, success: false) }
            guard opened else {
                finishResumable(session, success: false)
                sendText(fd: fd, status: 503, reason: "Service Unavailable", body: "Too many uploads are open. Try again shortly.")
                return
            }
            NXDiagnostics.shared.event("receive_start", id: req.query["job"] ?? "", total: size)
            sendJSON(fd: fd, status: 201, object: ["id": id, "expected_size": size])
        } catch {
            sendText(fd: fd, status: 409, reason: "Conflict", body: NXProblem.served(error))
        }
    }

    private func resumableWrite(fd: Int32, req: ParsedHTTPRequest, id: String) {
        guard !req.isChunked, let length = req.contentLength,
              let offset = req.query["offset"].flatMap(Int64.init) else {
            sendText(fd: fd, status: 411, reason: "Length Required", body: "A piece needs its offset and length.")
            return
        }
        let session: USBResumableUploads.Session
        switch resumable.beginWrite(id: id, offset: offset, length: length) {
        case .success(let s): session = s
        case .failure(.unknown):
            sendText(fd: fd, status: 404, reason: "Not Found", body: "This iPhone has no such upload.")
            return
        case .failure(.outOfRange):
            sendText(fd: fd, status: 416, reason: "Range Not Satisfiable", body: "The piece is outside the file.")
            return
        case .failure(.busy):
            sendText(fd: fd, status: 409, reason: "Conflict", body: "This upload is being finished or was stopped.")
            return
        }
        var written: Int64 = 0
        defer {
            resumable.endWrite(session, offset: offset, written: written)
            if resumable.closeIfStopped(session) { finishResumable(session, success: false) }
        }
        let progress = session.holds.lazy.compactMap { $0 as? USBIncomingUpload }.first
        let outFD = Darwin.open(session.stage.path, O_WRONLY)
        guard outFD >= 0 else {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: "The staged upload is gone.")
            return
        }
        defer { Darwin.close(outFD) }
        guard Darwin.lseek(outFD, off_t(offset), SEEK_SET) == off_t(offset) else {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: "Could not write the piece.")
            return
        }
        if req.header("expect")?.lowercased().contains("100-continue") == true {
            _ = LoopbackSocket.writeAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }
        let stillAllowed = Self.credentialCheck(req)
        let ok = streamRequestBodyToFD(clientFD: fd, req: req, outFD: outFD, onWrite: { count in
            written += Int64(count)
            if let progress, progress.advance(count) { onTransferStatus(progress.snapshot()) }
            return progress?.isCancelled != true && !resumable.shouldStop(session) && stillAllowed()
        })
        guard ok, written == length else {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: "Incomplete piece. Ask for the status and send the rest.")
            return
        }
        sendJSON(fd: fd, status: 200, object: ["ok": true, "written": written])
    }

    private func resumableCommit(fd: Int32, req: ParsedHTTPRequest, id: String) {
        guard let sha = try? USBUploadDigest.expected(req.header(USBUploadDigest.header)) else {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: "A commit needs the file's SHA-256.")
            return
        }
        let session: USBResumableUploads.Session
        switch resumable.beginCommit(id: id, sha256: sha) {
        case let .receipt(size, digest):
            sendJSON(fd: fd, status: 200, object: ["ok": true, "size": size, "sha256": digest, "receipt": true])
            return
        case .mismatch:
            sendText(fd: fd, status: 422, reason: "Unprocessable Content", body: "This upload was published with other bytes.")
            return
        case .stopped:
            sendText(fd: fd, status: 409, reason: "Conflict", body: "This upload was stopped. Nothing was published.")
            return
        case .missing(let count):
            sendText(fd: fd, status: 409, reason: "Conflict", body: "The upload is missing \(count) byte(s). Send them, then commit again.")
            return
        case .busy:
            sendText(fd: fd, status: 409, reason: "Conflict", body: "A piece is still being written.")
            return
        case .unknown:
            sendText(fd: fd, status: 404, reason: "Not Found", body: "This iPhone has no such upload.")
            return
        case .proceed(let s):
            session = s
        }
        let started = ProcessInfo.processInfo.systemUptime
        var published = false
        // Build 75 review (FIX-06): the receipt is kept as soon as the file is published, before the
        // answer goes out, so a PC that lost the answer finds it over Wi-Fi too. Ended once only.
        var ended = false
        defer {
            if !ended { resumable.finishCommit(session, sha256: published ? sha : nil) }
            finishResumable(session, success: published)
            NXDiagnostics.shared.event(published ? "receive_committed" : "receive_failed", id: session.query["job"] ?? "",
                                       total: session.size, elapsed: ProcessInfo.processInfo.systemUptime - started)
        }
        // Build 75 review (MED-03): the banner says "Verifying" and keeps being told about the copy while
        // a large file is saved and checked, so it (and the screen kept awake) doesn't time out.
        let progress = session.holds.compactMap { $0 as? USBIncomingUpload }
        for p in progress {
            p.verifying()
            onTransferStatus(p.snapshot())
        }
        var lastBeat = ProcessInfo.processInfo.systemUptime
        let heartbeat = {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastBeat >= 2 else { return }
            lastBeat = now
            for p in progress { self.onTransferStatus(p.snapshot()) }
        }
        // Every byte reaches storage first, then the stored copy is read back and checked.
        let syncFD = Darwin.open(session.stage.path, O_WRONLY)
        let synced = syncFD >= 0 && Darwin.fsync(syncFD) == 0
        if syncFD >= 0 { Darwin.close(syncFD) }
        guard synced else {
            NXDiagnostics.shared.event("receive_sync_failed", id: session.query["job"] ?? "", code: Int(errno))
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: "The iPhone could not save the file.")
            return
        }
        if let failure = USBUploadDigest.failure(expected: sha, staged: session.stage, onProgress: heartbeat) {
            NXDiagnostics.shared.event("receive_digest_mismatch", id: session.query["job"] ?? "")
            sendText(fd: fd, status: failure.status, reason: failure.reason, body: failure.body)
            return
        }
        let cancelled = session.holds.contains { ($0 as? USBIncomingUpload)?.isCancelled == true }
        // Build 76 (NX076-09): a commit sent with a key withdrawn since it started publishes nothing.
        guard !resumable.shouldStop(session), !cancelled, Self.credentialCheck(req)() else {
            sendText(fd: fd, status: 409, reason: "Conflict", body: "Upload cancelled.")
            return
        }
        do {
            // The destination must still be what the user approved.
            try validateScope(query: session.query, target: session.destination)
            var nowFolder: ObjCBool = false
            let stillExists = Files.fm.fileExists(atPath: session.destination.path, isDirectory: &nowFolder)
            let current = stillExists ? try stamp(session.destination) : nil
            guard !nowFolder.boolValue, current == session.approved else {
                sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "The destination changed. Nothing was replaced.")
                return
            }
            if stillExists {
                guard session.overwrite else {
                    sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "Destination file already exists.")
                    return
                }
                try Files.place(session.stage, at: session.destination, replacing: true)
            } else {
                try Files.fm.moveItem(at: session.stage, to: session.destination)
            }
            published = true
            resumable.finishCommit(session, sha256: sha)
            ended = true
            sendJSON(fd: fd, status: stillExists ? 200 : 201,
                     object: ["ok": true, "path": session.path, "size": session.size, "sha256": sha])
        } catch {
            sendText(fd: fd, status: 412, reason: "Precondition Failed", body: NXProblem.served(error))
        }
    }

    /// Deletes what is left of a staged upload and closes its progress line.
    private func finishResumable(_ session: USBResumableUploads.Session, success: Bool) {
        if !success { try? Files.fm.removeItem(at: session.stage) }
        for case let progress as USBIncomingUpload in session.holds {
            progress.finish(success: success)
            onTransferStatus(progress.snapshot())
        }
    }

    private func handleFilesMkdir(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? "/"
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            guard case let .local(url, keep, norm) = target, norm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Invalid folder path.")
                return
            }
            defer { withExtendedLifetime(keep) {} }
            try validateScope(req, target: url)
            var directory: ObjCBool = false
            if Files.fm.fileExists(atPath: url.path, isDirectory: &directory) {
                guard directory.boolValue else {
                    sendText(fd: fd, status: 412, reason: "Precondition Failed", body: "A file blocks the folder.")
                    return
                }
                sendText(fd: fd, status: 409, reason: "Conflict", body: "Folder already exists.")
                return
            }
            try Files.fm.createDirectory(at: url, withIntermediateDirectories: false)
            sendJSON(fd: fd, status: 201, object: ["ok": true])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: NXProblem.served(error))
        }
    }

    private func handleFilesRename(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let fromPath = req.query["from"] ?? ""
        let toPath = req.query["to"] ?? ""
        performMove(fd: fd, rootID: rootID, fromPath: fromPath, toPath: toPath, overwrite: false, version: req.query["version"])
    }

    private func performMove(fd: Int32, rootID: String, fromPath: String, toPath: String, overwrite: Bool, version: String? = nil) {
        do {
            let srcTarget = try resolveTarget(rootID: rootID, logicalPath: fromPath)
            let dstTarget = try resolveTarget(rootID: rootID, logicalPath: toPath)
            guard case let .local(srcURL, keep1, srcNorm) = srcTarget,
                  case let .local(dstURL, keep2, dstNorm) = dstTarget,
                  srcNorm != "/", dstNorm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Cannot rename root location.")
                return
            }
            defer { withExtendedLifetime((keep1, keep2)) {} }
            guard Files.fm.fileExists(atPath: srcURL.path) else {
                sendText(fd: fd, status: 404, reason: "Not Found", body: "Source item not found.")
                return
            }
            if let version {
                guard try stamp(srcURL) == version, srcURL.deletingLastPathComponent().standardizedFileURL.path == dstURL.deletingLastPathComponent().standardizedFileURL.path else {
                    throw ExplorerError("The item changed. Refresh the folder.", why: .changed)
                }
            }
            if srcNorm == dstNorm {
                sendJSON(fd: fd, status: 200, object: ["ok": true])
                return
            }
            // Case-only rename on APFS. Build 75: the shared recorded rename, so a crash between the two
            // steps puts the item back under its name on the next listing instead of leaving a hidden copy.
            if srcNorm.caseInsensitiveCompare(dstNorm) == .orderedSame {
                let desiredLeaf = (dstNorm as NSString).lastPathComponent
                let exactDst = dstURL.deletingLastPathComponent().appendingPathComponent(desiredLeaf)
                try FileActions.renameLocal(from: srcURL, to: exactDst)
                sendJSON(fd: fd, status: 200, object: ["ok": true])
                return
            }
            let existed = Files.fm.fileExists(atPath: dstURL.path)
            if existed && !overwrite {
                sendText(fd: fd, status: 409, reason: "Conflict", body: "Destination already exists.")
                return
            }
            if existed {
                // Build 74 review: recorded like every other replace, so a crash can't leave only a hidden copy.
                try Files.place(srcURL, at: dstURL, replacing: true)
            } else {
                try Files.fm.moveItem(at: srcURL, to: dstURL)
            }
            sendJSON(fd: fd, status: existed ? 204 : 201, object: ["ok": true])
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: NXProblem.served(error))
        }
    }

    private func handleFilesDelete(fd: Int32, req: ParsedHTTPRequest) {
        let rootID = req.query["root"] ?? "app_files"
        let path = req.query["path"] ?? ""
        do {
            let target = try resolveTarget(rootID: rootID, logicalPath: path)
            guard case let .local(url, keep, norm) = target, norm != "/" else {
                sendText(fd: fd, status: 403, reason: "Forbidden", body: "Cannot delete root location.")
                return
            }
            defer { withExtendedLifetime(keep) {} }
            guard Files.fm.fileExists(atPath: url.path) else {
                sendText(fd: fd, status: 404, reason: "Not Found", body: "Item not found.")
                return
            }
            if let version = req.query["version"] {
                guard try stamp(url) == version else { throw ExplorerError("The item changed. Refresh the folder.", why: .changed) }
            } else if !req.path.hasPrefix("/dav/") {
                throw ExplorerError("Refresh with an updated Companion before deleting.")
            }
            try Files.fm.removeItem(at: url)
            sendText(fd: fd, status: 204, reason: "No Content", body: "")
        } catch {
            sendText(fd: fd, status: 400, reason: "Bad Request", body: NXProblem.served(error))
        }
    }

    // MARK: RFC 4918 WebDAV Endpoint over USB (`/dav/<root>/<path>`)

    private func handleWebDAV(fd: Int32, req: ParsedHTTPRequest) {
        if req.method == "OPTIONS" {
            let hdr = """
            HTTP/1.1 200 OK\r
            DAV: 1, 2\r
            Allow: OPTIONS, PROPFIND, GET, HEAD, PUT, MKCOL, DELETE, MOVE\r
            Content-Length: 0\r
            Connection: close\r
            \r\n
            """
            _ = LoopbackSocket.writeAll(fd: fd, data: Data(hdr.utf8))
            return
        }

        let links = Self.davLinkPrefix(req.header("x-nx-dav-base"))
        let trimmed = req.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = trimmed.split(separator: "/").map(String.init)
        // parts[0] == "dav"
        if parts.count <= 1 {
            guard req.method == "PROPFIND" else {
                sendText(fd: fd, status: 405, reason: "Method Not Allowed", body: "Read-only DAV root.")
                return
            }
            let roots = availableRoots().filter { !$0.isPhotos }
            var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n"
            xml += Self.davResponseXML(href: links + "/dav/", displayName: "iPhone", isDir: true, size: 0, date: Date())
            if (req.header("depth") ?? "1").trimmingCharacters(in: .whitespaces) != "0" {
                for r in roots {
                    xml += Self.davResponseXML(href: links + "/dav/\(r.id)/", displayName: r.title, isDir: true, size: 0, date: Date())
                }
            }
            xml += "</D:multistatus>\n"
            sendBytes(fd: fd, status: 207, reason: "Multi-Status", contentType: "application/xml; charset=utf-8", data: Data(xml.utf8))
            return
        }

        let rootID = parts[1]
        let innerPath = parts.count > 2 ? "/" + parts.dropFirst(2).joined(separator: "/") : "/"

        switch req.method {
        case "PROPFIND":
            do {
                let target = try resolveTarget(rootID: rootID, logicalPath: innerPath)
                let depth = (req.header("depth") ?? "1").trimmingCharacters(in: .whitespaces)
                var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n"
                let baseHref = links + "/dav/" + rootID + (innerPath == "/" ? "/" : Self.percentEncodePath(innerPath))
                switch target {
                case let .placeVirtualRoot(place):
                    xml += Self.davResponseXML(href: links + "/dav/\(rootID)/", displayName: place.title, isDir: true, size: 0, date: Date())
                    if depth != "0" {
                        let entries = try usbRunThrowingAsyncBlocking { try await Places.shared.entries(for: place) }
                        for e in entries where !HiddenNames.isLeftOut(e.name) {
                            let h = links + "/dav/\(rootID)/" + Self.percentEncodePath(e.name) + (e.isFolder ? "/" : "")
                            xml += Self.davResponseXML(href: h, displayName: e.name, isDir: e.isFolder, size: e.bytes ?? 0, date: e.date ?? Date())
                        }
                    }
                case let .local(url, keep, norm):
                    defer { withExtendedLifetime(keep) {} }
                    var isDir: ObjCBool = false
                    guard Files.fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                        sendText(fd: fd, status: 404, reason: "Not Found", body: "Not Found")
                        return
                    }
                    let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let selfHref = isDir.boolValue && !baseHref.hasSuffix("/") ? baseHref + "/" : baseHref
                    xml += Self.davResponseXML(
                        href: selfHref,
                        displayName: norm == "/" ? rootID : url.lastPathComponent,
                        isDir: isDir.boolValue,
                        size: Int64(vals?.fileSize ?? 0),
                        date: vals?.contentModificationDate ?? Date()
                    )
                    if depth != "0" && isDir.boolValue {
                        let children = try Files.read(url) { try Directory.localEntries($0) }
                        for c in children where !HiddenNames.isLeftOut(c.name) {
                            let childLogical = norm == "/" ? "/" + c.name : norm + "/" + c.name
                            let h = links + "/dav/\(rootID)" + Self.percentEncodePath(childLogical) + (c.isFolder ? "/" : "")
                            xml += Self.davResponseXML(href: h, displayName: c.name, isDir: c.isFolder, size: c.bytes ?? 0, date: c.date ?? Date())
                        }
                    }
                }
                xml += "</D:multistatus>\n"
                sendBytes(fd: fd, status: 207, reason: "Multi-Status", contentType: "application/xml; charset=utf-8", data: Data(xml.utf8))
            } catch {
                sendText(fd: fd, status: 404, reason: "Not Found", body: NXProblem.served(error))
            }
        case "GET", "HEAD":
            do {
                let target = try resolveTarget(rootID: rootID, logicalPath: innerPath)
                guard case let .local(url, keep, _) = target else {
                    sendText(fd: fd, status: 405, reason: "Method Not Allowed", body: "Directory cannot be downloaded.")
                    return
                }
                defer { withExtendedLifetime(keep) {} }
                streamLocalFile(fd: fd, url: url, req: req, headOnly: req.method == "HEAD", asAttachment: false)
            } catch {
                sendText(fd: fd, status: 404, reason: "Not Found", body: NXProblem.served(error))
            }
        case "PUT":
            let overwrite = req.header("overwrite")?.uppercased() != "F"
            performStagedUpload(fd: fd, req: req, rootID: rootID, logicalPath: innerPath, overwrite: overwrite)
        case "MKCOL":
            let syntheticReq = ParsedHTTPRequest(
                method: "POST",
                path: "/_nx_usb/files/mkdir",
                query: ["root": rootID, "path": innerPath],
                headers: req.headers,
                leftoverBody: Data()
            )
            handleFilesMkdir(fd: fd, req: syntheticReq)
        case "DELETE":
            let syntheticReq = ParsedHTTPRequest(
                method: "DELETE",
                path: req.path,
                query: ["root": rootID, "path": innerPath],
                headers: req.headers,
                leftoverBody: Data()
            )
            handleFilesDelete(fd: fd, req: syntheticReq)
        case "MOVE":
            guard let destHeader = req.header("destination"),
                  let destPath = Self.extractDAVDestinationPath(destHeader, rootID: rootID) else {
                sendText(fd: fd, status: 400, reason: "Bad Request", body: "Invalid Destination header.")
                return
            }
            let overwrite = req.header("overwrite")?.uppercased() != "F"
            performMove(fd: fd, rootID: rootID, fromPath: innerPath, toPath: destPath, overwrite: overwrite)
        default:
            sendText(fd: fd, status: 405, reason: "Method Not Allowed", body: "Unsupported method.")
        }
    }

    // MARK: HTTP Parsing & Streaming I/O Helpers

    private func readRequestHeader(fd: Int32) -> ParsedHTTPRequest? {
        var buffer = Data()
        let chunk = UnsafeMutablePointer<UInt8>.allocate(capacity: 8192)
        defer { chunk.deallocate() }
        let marker = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var sepRange: Range<Data.Index>?
        while buffer.count < 65_536 {
            if let r = buffer.range(of: marker) {
                sepRange = r
                break
            }
            let n = Darwin.recv(fd, chunk, 8192, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            buffer.append(chunk, count: n)
        }
        guard let sep = sepRange,
              let headStr = String(data: buffer[..<sep.lowerBound], encoding: .utf8) else {
            return nil
        }
        let leftover = Data(buffer[sep.upperBound...])
        let lines = headStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        let (rawPath, rawQuery): (String, String) = {
            if let qIdx = rawTarget.firstIndex(of: "?") {
                return (String(rawTarget[..<qIdx]), String(rawTarget[rawTarget.index(after: qIdx)...]))
            }
            return (rawTarget, "")
        }()
        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        var query: [String: String] = [:]
        if !rawQuery.isEmpty {
            for pair in rawQuery.split(separator: "&") {
                if let eq = pair.firstIndex(of: "=") {
                    let k = String(pair[..<eq]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(pair[..<eq])
                    let v = String(pair[pair.index(after: eq)...]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
                    query[k] = v
                } else {
                    let k = String(pair).removingPercentEncoding ?? String(pair)
                    query[k] = ""
                }
            }
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        return ParsedHTTPRequest(method: method, path: decodedPath, query: query, headers: headers, leftoverBody: leftover)
    }

    private func streamRequestBodyToFD(clientFD: Int32, req: ParsedHTTPRequest, outFD: Int32, onWrite: (Int) -> Bool = { _ in true }) -> Bool {
        func writeAllDisk(_ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
            var written = 0
            while written < count {
                let n = Darwin.write(outFD, bytes.advanced(by: written), count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard n > 0 else { return false }
                written += n
            }
            return onWrite(count)
        }

        if req.isChunked {
            var pending = req.leftoverBody
            let tmp = UnsafeMutablePointer<UInt8>.allocate(capacity: 65_536)
            defer { tmp.deallocate() }
            let crlf = Data([0x0D, 0x0A])

            func ensureBytes(_ minCount: Int) -> Bool {
                while pending.count < minCount {
                    let n = Darwin.recv(clientFD, tmp, 65_536, 0)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    pending.append(tmp, count: n)
                }
                return true
            }

            while true {
                while pending.range(of: crlf) == nil {
                    let n = Darwin.recv(clientFD, tmp, 65_536, 0)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    pending.append(tmp, count: n)
                }
                guard let lineEnd = pending.range(of: crlf),
                      let sizeStr = String(data: pending[..<lineEnd.lowerBound], encoding: .ascii)?
                        .split(separator: ";").first?.trimmingCharacters(in: .whitespaces),
                      let chunkSize = Int(sizeStr, radix: 16) else {
                    return false
                }
                pending.removeSubrange(..<lineEnd.upperBound)
                if chunkSize == 0 { return true }
                guard ensureBytes(chunkSize + 2) else { return false }
                let ok = pending.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return false }
                    return writeAllDisk(base, chunkSize)
                }
                guard ok else { return false }
                pending.removeSubrange(..<(chunkSize + 2))
            }
        }

        let expected = req.contentLength ?? 0
        if expected <= 0 { return true }
        var remaining = expected
        if !req.leftoverBody.isEmpty {
            let take = Int(min(Int64(req.leftoverBody.count), remaining))
            let ok = req.leftoverBody.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                return writeAllDisk(base, take)
            }
            guard ok else { return false }
            remaining -= Int64(take)
        }
        let bufSize = 131_072
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
        defer { buf.deallocate() }
        while remaining > 0 {
            let toRead = Int(min(Int64(bufSize), remaining))
            let n = Darwin.recv(clientFD, buf, toRead, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            guard writeAllDisk(buf, n) else { return false }
            remaining -= Int64(n)
        }
        return true
    }

    private func streamLocalFile(fd: Int32, url: URL, req: ParsedHTTPRequest, headOnly: Bool, asAttachment: Bool,
                                 extraHeaders: [String: String] = [:]) {
        var isDir: ObjCBool = false
        guard Files.fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            sendText(fd: fd, status: 404, reason: "Not Found", body: "File not found.")
            return
        }
        let fileFD = Darwin.open(url.path, O_RDONLY)
        guard fileFD >= 0 else {
            sendText(fd: fd, status: 403, reason: "Forbidden", body: "Could not open file.")
            return
        }
        defer { Darwin.close(fileFD) }
        var st = stat()
        guard fstat(fileFD, &st) == 0 else {
            sendText(fd: fd, status: 500, reason: "Internal Server Error", body: "Could not stat file.")
            return
        }
        let totalSize = Int64(st.st_size)
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"

        var start: Int64 = 0
        var end: Int64 = max(totalSize - 1, 0)
        var status = 200
        var reason = "OK"
        var extra: [String: String] = extraHeaders.merging(["Accept-Ranges": "bytes"]) { _, own in own }

        if asAttachment {
            let safeDisp = url.lastPathComponent.replacingOccurrences(of: "\"", with: "_")
            extra["Content-Disposition"] = "attachment; filename=\"\(safeDisp)\""
        }

        if let rangeHdr = req.header("range"), totalSize > 0 {
            if let (rStart, rEnd) = Self.parseRangeHeader(rangeHdr, total: totalSize) {
                start = rStart
                end = rEnd
                status = 206
                reason = "Partial Content"
                extra["Content-Range"] = "bytes \(start)-\(end)/\(totalSize)"
            } else {
                var hdr = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = LoopbackSocket.writeAll(fd: fd, data: Data(hdr.utf8))
                hdr.removeAll()
                return
            }
        }

        let sendLen = totalSize == 0 ? 0 : (end - start + 1)
        var hdr = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(mime)\r\nContent-Length: \(sendLen)\r\nConnection: close\r\n"
        for (k, v) in extra {
            hdr += "\(k): \(v)\r\n"
        }
        hdr += "\r\n"
        guard LoopbackSocket.writeAll(fd: fd, data: Data(hdr.utf8)) else { return }
        if headOnly || sendLen == 0 { return }

        if start > 0 {
            _ = Darwin.lseek(fileFD, off_t(start), SEEK_SET)
        }
        let bufSize = 131_072
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }
        var remaining = sendLen
        // Build 76 review (B76-11): a file or photo sent with a PC's pairing key stops when this iPhone revokes
        // or disconnects that PC, even partway (files/download, photos/download and every other route here).
        var access = NXAccessWatch(Self.credentialCheck(req))
        let began = ProcessInfo.processInfo.systemUptime
        if !NXDiagnostics.operation.isEmpty { NXDiagnostics.shared.event("send_start", total: sendLen, code: status) }
        defer {
            if remaining > 0 || !NXDiagnostics.operation.isEmpty {
                NXDiagnostics.shared.event(remaining == 0 ? "send_written" : "send_short", bytes: sendLen - remaining, total: sendLen,
                                           code: status, elapsed: ProcessInfo.processInfo.systemUptime - began)
            }
        }
        while remaining > 0 {
            let toRead = Int(min(Int64(bufSize), remaining))
            let n = Darwin.read(fileFD, buf, toRead)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            if access.ended(after: n) { break }
            if !LoopbackSocket.writeAll(fd: fd, bytes: buf, count: n) { break }
            remaining -= Int64(n)
        }
    }

    private func sendJSON(fd: Int32, status: Int, object: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{}".utf8)
        let reason = [201: "Created", 204: "No Content", 400: "Bad Request", 403: "Forbidden", 409: "Conflict", 413: "Payload Too Large"][status] ?? "OK"
        sendBytes(fd: fd, status: status, reason: reason, contentType: "application/json; charset=utf-8", data: data)
    }

    private func sendText(fd: Int32, status: Int, reason: String, body: String) {
        sendBytes(fd: fd, status: status, reason: reason, contentType: "text/plain; charset=utf-8", data: Data(body.utf8))
    }

    private func sendBytes(fd: Int32, status: Int, reason: String, contentType: String, data: Data, extraHeaders: [String: String] = [:]) {
        if status >= 400 { NXDiagnostics.shared.event("phone_http_error", code: status) }
        var hdr = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n"
        for (k, v) in extraHeaders {
            hdr += "\(k): \(v)\r\n"
        }
        hdr += "\r\n"
        guard LoopbackSocket.writeAll(fd: fd, data: Data(hdr.utf8)) else { return }
        if !data.isEmpty {
            _ = LoopbackSocket.writeAll(fd: fd, data: data)
        }
    }

    /// The PIN from `X-NX-Pin`, `Authorization: Bearer <PIN>` or `Authorization: Basic` (any user name, the PIN as
    /// password). A `pin` in the link is ignored, so the PIN never ends up in browser history or logs.
    /// Build 76 (NX076-09): whether the request's credential still holds, checked while it writes. A pairing
    /// key (32 characters or more) stops holding when its trust is revoked or disconnected on this iPhone, so
    /// a write in progress stops and its file isn't published; a PIN is checked when the request starts, as before.
    static func credentialCheck(_ req: ParsedHTTPRequest) -> () -> Bool {
        guard let supplied = suppliedPin(xNXPin: req.header("x-nx-pin"), authorization: req.header("authorization")),
              supplied.count >= 32 else { return { true } }
        return { TrustedPCKeys.shared.matches(supplied) }
    }

    static func suppliedPin(xNXPin: String?, authorization: String?) -> String? {
        // The iPhone shows the PIN as "123 456", so spaces typed with it are ignored.
        func clean(_ raw: Substring) -> String? {
            let pin = String(raw.filter { !$0.isWhitespace })
            return pin.isEmpty ? nil : pin
        }
        if let p = xNXPin, let pin = clean(Substring(p)) { return pin }
        guard let auth = authorization?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let lower = auth.lowercased()
        if lower.hasPrefix("bearer ") {
            return clean(auth.dropFirst(7))
        }
        if lower.hasPrefix("basic ") {
            let encoded = auth.dropFirst(6).trimmingCharacters(in: .whitespaces)
            guard let decoded = Data(base64Encoded: encoded).flatMap({ String(data: $0, encoding: .utf8) }),
                  let colon = decoded.firstIndex(of: ":") else { return nil }
            return clean(decoded[decoded.index(after: colon)...])
        }
        return nil
    }

    /// The path the PC sees in front of `/dav`. NewExplorer Companion serves the iPhone at `/iphone/dav/`, so it
    /// asks for links with that prefix; anything else gets plain `/dav/` links.
    static func davLinkPrefix(_ requested: String?) -> String {
        requested?.trimmingCharacters(in: .whitespacesAndNewlines) == "/iphone" ? "/iphone" : ""
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ba = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ba.count == bb.count, !ba.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ba.count { diff |= ba[i] ^ bb[i] }
        return diff == 0
    }

    static func normalizeLogicalPath(_ raw: String) throws -> String {
        if raw.contains("\0") || raw.contains("\\") {
            throw ExplorerError("Invalid path characters.", why: .name)
        }
        var segs: [String] = []
        for s in raw.split(separator: "/") {
            let str = String(s)
            if str.isEmpty || str == "." { continue }
            if str == ".." { throw ExplorerError("Path traversal is not allowed.") }
            segs.append(str)
        }
        return "/" + segs.joined(separator: "/")
    }

    static func parseRangeHeader(_ raw: String, total: Int64) -> (Int64, Int64)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let pieces = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 2 else { return nil }
        if pieces[0].isEmpty {
            guard let suffix = Int64(pieces[1]), suffix > 0 else { return nil }
            let start = max(0, total - suffix)
            return (start, total - 1)
        }
        guard let start = Int64(pieces[0]), start >= 0, start < total else { return nil }
        let end: Int64
        if pieces[1].isEmpty {
            end = total - 1
        } else {
            guard let parsedEnd = Int64(pieces[1]), parsedEnd >= start else { return nil }
            end = min(parsedEnd, total - 1)
        }
        return (start, end)
    }

    private static func percentEncodePath(_ path: String) -> String {
        let allowed = CharacterSet.urlPathAllowed
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func rfc1123(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return fmt.string(from: date)
    }

    private static func davResponseXML(href: String, displayName: String, isDir: Bool, size: Int64, date: Date) -> String {
        var xml = "  <D:response>\n    <D:href>\(xmlEscape(href))</D:href>\n    <D:propstat>\n      <D:prop>\n"
        xml += "        <D:displayname>\(xmlEscape(displayName))</D:displayname>\n"
        xml += "        <D:getlastmodified>\(xmlEscape(rfc1123(date)))</D:getlastmodified>\n"
        if isDir {
            xml += "        <D:resourcetype><D:collection/></D:resourcetype>\n"
        } else {
            xml += "        <D:resourcetype/>\n        <D:getcontentlength>\(size)</D:getcontentlength>\n"
        }
        xml += "      </D:prop>\n      <D:status>HTTP/1.1 200 OK</D:status>\n    </D:propstat>\n  </D:response>\n"
        return xml
    }

    private static func extractDAVDestinationPath(_ raw: String, rootID: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let pathPart: String
        if let url = URL(string: trimmed), !url.path.isEmpty {
            pathPart = url.path
        } else {
            pathPart = trimmed.removingPercentEncoding ?? trimmed
        }
        let prefix = "/dav/\(rootID)"
        guard pathPart.hasPrefix(prefix) else { return nil }
        let rest = String(pathPart.dropFirst(prefix.count))
        return rest.isEmpty ? "/" : rest
    }
}

private final class USBOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.withLock {
            guard !done else { return false }
            done = true
            return true
        }
    }
}

// MARK: - USB Bridge Service Singleton (Coordinates Both Directions + ScreenWakeLock)

/// Build 75 (NX075-08): holds one screen wake token while a copy runs and none otherwise.
@MainActor
final class TransferWakeHolder {
    private let lock: ScreenWakeLock
    private var token: UUID?

    init(lock: ScreenWakeLock) { self.lock = lock }

    var isHolding: Bool { token != nil }

    func update(active: Bool) {
        if active, token == nil {
            token = lock.acquire()
        } else if !active, let held = token {
            lock.release(held)
            token = nil
        }
    }
}

@MainActor
final class USBBridgeService: ObservableObject {
    static let shared = USBBridgeService()
    nonisolated static let defaultIPhonePort: UInt16 = 27889
    nonisolated static let defaultReversePort: UInt16 = 27890

    @Published private(set) var isRunning = false
    @Published private(set) var startedAutomatically = false
    @Published private(set) var pairingPin = ""
    /// True after the iPhone replaced the PIN because too many different wrong PINs were tried.
    @Published private(set) var pinRotatedAfterWrongTries = false
    @Published private(set) var iphonePort: UInt16 = 0
    @Published private(set) var reversePort: UInt16 = 0
    /// The entrance of the PC on the cable now (`USBReverseTunnel`), 0 without one.
    @Published private(set) var localProxyPort: UInt16 = 0
    @Published private(set) var connectedPeer: USBPeerInfo?
    @Published private(set) var standbyStreams = 0
    /// Build 75 review (FIX-01): the running tunnel, readable off the main actor.
    private final class TunnelBox: @unchecked Sendable {
        let lock = NSLock()
        var tunnel: USBReverseTunnel?
    }
    private nonisolated static let liveTunnel = TunnelBox()

    /// True when the PC has at least one live connection waiting on the cable. Cheap, off the main actor.
    /// `entrance`: the PC behind this port. Nil: the one on the cable now.
    nonisolated static func cableStandbyLive(entrance: Int? = nil) -> Bool {
        guard let tunnel = liveTunnel.lock.withLock({ liveTunnel.tunnel }) else { return false }
        return tunnel.liveStandby(entrance: entrance.map(UInt16.init(truncatingIfNeeded:))) > 0
    }

    /// True when the PC has no live connection on the cable, neither waiting nor in use. While the cable is in, all
    /// of them can be in use for a moment.
    nonisolated static func cableIsOut(entrance: Int? = nil) -> Bool {
        guard let tunnel = liveTunnel.lock.withLock({ liveTunnel.tunnel }) else { return true }
        return tunnel.isOut(entrance: entrance.map(UInt16.init(truncatingIfNeeded:)))
    }

    /// True when the PC on the cable shows another certificate than the PC with this peer id. False when either is unknown.
    nonisolated static func cableGoesToAnotherPC(than peerID: String?) -> Bool {
        guard let tunnel = liveTunnel.lock.withLock({ liveTunnel.tunnel }),
              let there = CompanionPeer.normalized(tunnel.peerFingerprint),
              let wanted = CompanionPeer.normalized(peerID) else { return false }
        return there != wanted
    }
    @Published private(set) var lastError: String?
    @Published private(set) var lastActivity: Date?
    /// The NewExplorer Companion version on the PC at the other end of the cable, once known.
    @Published private(set) var peerCompanionVersion: String?
    @Published private(set) var peerCompanionName: String?
    /// That Companion can take a newer version of itself over USB (1.0.41 and later).
    @Published private(set) var peerCanSelfUpdate = false
    @Published private(set) var companionUpdateBusy = false
    @Published private(set) var companionUpdateMessage: String?
    @Published private(set) var pcTransfer: USBPCTransferSnapshot? {
        // Build 75 (NX075-08): the screen stays awake only while the PC is copying to or from this iPhone.
        didSet {
            transferWake.update(active: pcCopying)
            if !pcCopying { reconcileAutomaticStop() }
        }
    }
    /// Build 79 (NX079-04): the saves of a PC that takes a Cancel from here, each with a bar of its own.
    @Published private(set) var pcSaves: [USBPCSaves.Row] = [] {
        didSet {
            transferWake.update(active: pcCopying)
            if !pcCopying { reconcileAutomaticStop() }
        }
    }
    private let saves = USBPCSaves()
    private var savesClock: Task<Void, Never>?
    /// The PC copies to or from this iPhone right now. A paused save isn't that, though it is still open.
    var pcCopying: Bool { pcTransfer?.active == true || pcSaves.contains(where: \.awake) }
    private var reportOrder = USBPCReportOrder()
    private var pcTransferExpiry: Task<Void, Never>?
    /// The Wi-Fi link to the PC (to a trusted PC), while it runs.
    @Published private(set) var wifiLinkState: PhoneWiFiLinkState = .off
    @Published private(set) var wifiLinkPCName: String?
    private var wifiLink: PhoneWiFiLink?

    private var httpServer: USBHTTPServer?
    private var reverseTunnel: USBReverseTunnel?
    private var cableWatchTask: Task<Void, Never>?
    private let transferWake: TransferWakeHolder
    /// Build 75 (NX075-08): the app is in the background, so an idle Wi-Fi link stays paused.
    private(set) var inBackground = false
    private var generation: UInt64 = 0
    private var httpGeneration: UInt64 = 0
    private var paneProvider: @MainActor () -> [USBPaneFolderSnapshot] = { [] }

    /// Build 75 (NX075-08): tests pass their own wake lock, so the real screen is never touched.
    init(wakeLock: ScreenWakeLock? = nil) {
        transferWake = TransferWakeHolder(lock: wakeLock ?? .shared)
    }

    // MARK: Build 79 (NX079-04): Save to PC jobs that can be cancelled here

    /// Cancel on a Save to PC. The PC hears it in the answer to its next report and says how it ended.
    func cancelPCSave(_ job: String) {
        guard saves.cancel(job) else { return }
        NXDiagnostics.shared.event("pc_save_cancel", id: job)
        showSaves()
    }

    /// Puts away the bar of a save that isn't heard of any more.
    func hidePCSave(_ job: String) {
        saves.hide(job)
        showSaves()
    }

    /// The bars follow the reports, and once a second the time, since a report that doesn't come changes them too.
    private func showSaves() {
        let rows = saves.rows()
        if rows != pcSaves { pcSaves = rows }
        if rows.isEmpty {
            savesClock?.cancel()
            savesClock = nil
        } else if savesClock == nil {
            savesClock = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    self.showSaves()
                }
            }
        }
    }

    private func forgetSaves() {
        savesClock?.cancel()
        savesClock = nil
        saves.removeAll()
        pcSaves = []
    }

    /// Build 75 (NX075-08): for tests, takes a PC copy's progress report as the local server would.
    func receiveTransferStatusForTests(_ snapshot: USBPCTransferSnapshot?) {
        pcTransfer = snapshot
    }

    var formattedPin: String {
        guard pairingPin.count == 6 else { return pairingPin }
        let mid = pairingPin.index(pairingPin.startIndex, offsetBy: 3)
        return "\(pairingPin[..<mid]) \(pairingPin[mid...])"
    }

    func registerPaneProvider(_ provider: @escaping @MainActor () -> [USBPaneFolderSnapshot]) {
        paneProvider = provider
    }

    /// Starts the iPhone's local server (used by both the cable and Wi-Fi) if it isn't running yet.
    private func ensureHTTPServer(port reqIPhone: UInt16) throws {
        guard httpServer == nil else { return }
        httpGeneration &+= 1
        let gen = httpGeneration
        let pin = Self.generateSixDigitPin()

        let http = USBHTTPServer(pin: pin, phoneID: PhoneWiFiLinkIdentity.current().id, paneProvider: { [weak self] in
            self?.paneProvider() ?? []
        }, onActivity: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen else { return }
                self.lastActivity = Date()
            }
        }, onPinRotated: { [weak self] newPin in
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen else { return }
                self.pairingPin = newPin
                self.pinRotatedAfterWrongTries = true
            }
        }, onTransferStatus: { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen else { return }
                // A late terminal report from the previous queue item must not replace a newer job.
                guard self.reportOrder.accept(snapshot) else { return }
                self.pcTransfer = snapshot
                self.pcTransferExpiry?.cancel()
                self.pcTransferExpiry = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: snapshot.active ? 8_000_000_000 : 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.pcTransfer = nil
                }
            }
        }, onSaveReport: { [weak self, saves] snapshot in
            let reply = saves.receive(snapshot)
            if reply.settled != 0 { NXDiagnostics.shared.event("pc_save_cancel_end", id: snapshot.id, item: snapshot.saved, code: reply.settled) }
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen else { return }
                self.showSaves()
            }
            return reply
        })
        do {
            try http.start(port: reqIPhone) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.httpGeneration == gen else { return }
                    // Sample again on the main actor, even if callbacks arrived out of order.
                    self.isServing = self.httpServer?.listening == true
                }
            }
        } catch {
            lastError = NXProblem.text(error, doing: .cable, at: .iphone)
            throw error
        }
        httpServer = http
        isServing = http.listening
        pairingPin = pin
        pinRotatedAfterWrongTries = false
        iphonePort = http.port
        // Build 75 (NX075-08): no wake token here any more. An idle link lets the screen lock as usual;
        // `pcTransfer` holds one only while a copy runs.
    }

    /// Stops the local server once neither the cable nor Wi-Fi needs it.
    private func stopHTTPServerIfUnused() {
        guard !isRunning, wifiLink == nil, httpServer != nil else { return }
        httpGeneration &+= 1
        httpServer?.stop()
        httpServer = nil
        isServing = false
        iphonePort = 0
        pinRotatedAfterWrongTries = false
        pcTransferExpiry?.cancel()
        pcTransferExpiry = nil
        reportOrder = USBPCReportOrder()
        pcTransfer = nil
        forgetSaves()
    }

    /// Starts USB Cable Mode: the local server plus the USB listener and tunnel to the PC Companion.
    func start(iphonePort reqIPhone: UInt16 = USBBridgeService.defaultIPhonePort,
               reversePort reqReverse: UInt16 = USBBridgeService.defaultReversePort) throws {
        guard !isRunning else { return }
        startedAutomatically = false
        lastError = nil
        generation &+= 1
        let gen = generation
        let hadServer = httpServer != nil
        try ensureHTTPServer(port: reqIPhone)

        let rev = USBReverseTunnel(onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                self.reverseReady = self.reverseTunnel?.listening == true
            }
        }) { [weak self] peer, count, entrance in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                let changed = self.connectedPeer != peer
                self.localProxyPort = entrance
                self.reverseReady = self.reverseTunnel?.listening == true
                self.connectedPeer = peer
                self.standbyStreams = count
                if changed {
                    self.updateCableWatch()
                    if peer != nil {
                        Task {
                            await self.refreshPeerCompanion()
                            await self.syncTrust()
                        }
                    } else {
                        self.reconcileAutomaticStop()
                    }
                }
            }
        }
        do {
            try rev.start(reversePort: reqReverse)
        } catch {
            if !hadServer { stopHTTPServerIfUnused() }
            lastError = NXProblem.text(error, doing: .cable, at: .iphone)
            throw error
        }

        reverseTunnel = rev
        reverseReady = rev.listening
        Self.liveTunnel.lock.withLock { Self.liveTunnel.tunnel = rev }
        reversePort = rev.reversePort
        isRunning = true
        refreshWiFiLink()
    }

    /// The saved Companions the Wi-Fi link can go to.
    var wifiLinkCandidates: [SavedWebDAVServer] {
        SavedWebDAVServers.shared.all.filter(PhoneWiFiLinkTarget.eligible)
    }

    /// Starts, restarts or stops the Wi-Fi link to match the switch and the chosen PC.
    /// The Wi-Fi link needs only the local server, never the USB part of USB Cable Mode.
    func refreshWiFiLink(settings given: USBSettings? = nil) {
        let settings = given ?? .shared
        let candidates = wifiLinkCandidates
        let server = candidates.first { $0.id == settings.wifiLinkServerID } ?? candidates.first
        var target: PhoneWiFiLinkTarget?
        // B76-03: the link to the PC uses the saved Wi-Fi password, which the PC takes for the link.
        if settings.wifiLink, let server, case let .token(token)? = SavedWebDAVServers.shared.savedAuth(for: server) {
            target = PhoneWiFiLinkTarget(server: server, token: token)
        }
        // B76-10: a link the PC held with Disconnect starts again once the PC's pairing is no longer paused.
        if let current = wifiLink,
           Self.keepsWiFiLink(sameTarget: current.target == target, serverRunning: httpServer != nil,
                              heldByPC: current.isHeldByPC, pcPaused: server.flatMap { TrustedPCs.shared.record(for: $0) }?.pcPaused == true) {
            return
        }
        wifiLink?.stop()
        wifiLink = nil
        wifiLinkState = .off
        wifiLinkPCName = nil
        guard let target else {
            stopHTTPServerIfUnused()
            return
        }
        do {
            try ensureHTTPServer(port: Self.defaultIPhonePort)
        } catch {
            wifiLinkState = .failed(NXProblem.text(error, doing: .wifiLink, at: .iphone))
            return
        }
        guard iphonePort > 0, let httpServer else { return }
        let gen = httpGeneration
        let link = PhoneWiFiLink(target: target, identity: .current(), localPort: iphonePort, onPairing: { [weak self] hold in
            // Build 76 (NX076-09): the PC turned the link away over this iPhone's pairing: ask it how it stands.
            // B76-10: "paused" too, so this iPhone keeps the PC's Disconnect and sees its Connect later.
            guard hold == "check" || hold == "paused" else { return }
            Task { @MainActor [weak self] in await self?.syncTrust() }
        }, canServe: { [weak httpServer] in httpServer?.listening == true },
           onLocalFailure: { [weak httpServer] in httpServer?.checkListener() }) { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.httpGeneration == gen, self.wifiLink?.target == target else { return }
                self.wifiLinkState = state
                if case .failed = state { self.lookForLinkPC(after: 0, broken: true) }
            }
        }
        wifiLink = link
        wifiLinkPCName = target.pcName
        wifiLinkState = .connecting
        link.start()
        if inBackground && !pcCopying { link.pause() }
    }

    /// Build 75 (NX075-08, F-14): in the background with nothing copying, the Wi-Fi link stops keeping
    /// connections open to the PC, so iOS isn't asked to reconnect again and again.
    /// Build 83 (review repair 2, rule 2): whether the 2-second foreground cable watcher should run.
    nonisolated static func shouldWatchCable(inBackground: Bool, hasPeer: Bool, hasTunnel: Bool) -> Bool {
        !inBackground && hasPeer && hasTunnel
    }

    /// Build 83 (review repair 2, rule 2): while in front with a PC connected over the cable, checks open
    /// standby sockets every 2 seconds (`liveStandby`, which sends nothing) so a pulled cable is noticed at once.
    private func updateCableWatch() {
        if Self.shouldWatchCable(inBackground: inBackground, hasPeer: connectedPeer != nil, hasTunnel: reverseTunnel != nil) {
            guard cableWatchTask == nil else { return }
            cableWatchTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, let self,
                          Self.shouldWatchCable(inBackground: self.inBackground,
                                                hasPeer: self.connectedPeer != nil,
                                                hasTunnel: self.reverseTunnel != nil),
                          let tunnel = self.reverseTunnel else { break }
                    _ = tunnel.liveStandby()
                }
                self?.cableWatchTask = nil
            }
        } else {
            cableWatchTask?.cancel()
            cableWatchTask = nil
        }
    }

    func enterBackground(busy: Bool) {
        inBackground = true
        updateCableWatch()
        guard !busy, !pcCopying else { return }
        wifiLink?.pause()
    }

    func enterForeground() {
        let woke = inBackground
        inBackground = false
        httpServer?.checkListener()
        reverseTunnel?.checkListeners()
        _ = reverseTunnel?.liveStandby()
        updateCableWatch()
        wifiLink?.resume(refreshIdle: woke)
        reconcileAutomaticStop()
    }

    /// Exercise the real probe and its published transitions without opening a LAN connection.
    func simulateStaleListenerForTests() {
        wifiLinkState = .ready(1)
        httpServer?.checkListener(expected: "obsolete")
    }

    /// Build 75 (NX075-08): for tests, the number of wake tokens this service holds.
    var holdsWakeToken: Bool { transferWake.isHolding }

    /// Build 58: when a trusted PC is saved, the link to it starts by itself (app start, back to
    /// the app, trust turned on), only while this iPhone is on Wi-Fi. A PC that isn't trusted
    /// still needs the link started by hand.
    /// Build 76 (NX076-09): "trusted" means approved on both sides and not disconnected here. Each time,
    /// the pairings are first settled with their PCs (an approval, a revocation from either side).
    /// Build 76 review (B76-10): the link starts only after that settling has finished, so a PC that revoked
    /// this iPhone while it was away gets no file traffic with the old key. A PC that can't be reached is
    /// given up on after a few seconds (`trustSession`).
    func startTrustedLinkIfPossible(settings given: USBSettings? = nil) {
        Task {
            await Self.afterTrustSync(sync: { await self.syncTrust() }, start: { self.startTrustedLink(settings: given) })
        }
        lookForLinkPC()
    }

    // MARK: Build 85: the PC of the Wi-Fi link is found again

    private var looking: Task<Void, Never>?
    private var lookedAt: TimeInterval = -.infinity
    private var networkTold: Task<Void, Never>?

    /// The link knows only the saved address. When it isn't up after a moment, the PC may have a new one, so its announcement is
    /// looked for. Once each time the app comes to the front or the network changes, and after a broken link at most once a minute.
    func lookForLinkPC(after wait: Double = 1.5, broken: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard looking == nil, !inBackground, !broken || now - lookedAt >= 60 else { return }
        lookedAt = now
        looking = Task { [weak self] in
            defer { self?.looking = nil }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.inBackground, !self.wifiOutboundReady, WiFiStatus.shared.isOnWiFi,
                  let server = TrustedPCs.shared.preferredServer(in: self.wifiLinkCandidates, lastUsedID: USBSettings.shared.wifiLinkServerID),
                  let auth = SavedWebDAVServers.shared.auth(for: server),
                  // Only a PC at a new address: then the saved one has moved, and the link goes there.
                  let session = await PCRefinder.find(server, auth: auth) else { return }
            session.disconnect()
            await self.syncTrust()
            self.startTrustedLink()
        }
    }

    /// Another Wi-Fi, or a new address in it: the link starts again by itself, as when the app comes to the front.
    func watchNetwork() {
        WiFiStatus.shared.onChange { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // A change comes as several notes within a second.
                self.networkTold?.cancel()
                self.networkTold = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self, !Task.isCancelled, !self.inBackground else { return }
                    self.wifiLink?.resume(refreshIdle: true)
                    self.startTrustedLinkIfPossible()
                }
            }
        }
    }

    /// B76-10: the order used above, kept apart so a test can check it: settle the pairings, then start.
    static func afterTrustSync(sync: @MainActor () async -> Void, start: @MainActor () -> Void) async {
        await sync()
        start()
    }

    /// B76-10: whether the running Wi-Fi link can stay as it is. A link held by the PC's Disconnect is
    /// replaced once this iPhone has seen the PC say Connect (the pairing is no longer paused).
    nonisolated static func keepsWiFiLink(sameTarget: Bool, serverRunning: Bool, heldByPC: Bool, pcPaused: Bool) -> Bool {
        guard sameTarget, serverRunning else { return false }
        return !heldByPC || pcPaused
    }

    static func shouldStartUSB(settings: USBSettings, servers: [SavedWebDAVServer], trust: TrustedPCs) -> Bool {
        settings.automaticUSB && servers.contains {
            PhoneWiFiLinkTarget.eligible($0) && trust.allowsRoute($0) && trust.key(for: $0) != nil
        }
    }

    /// Build 83, part 2: automatic USB stops by itself only when it started automatically, no PC is
    /// connected over the cable, nothing is being copied, the app is in front, and no saved PC is
    /// allowed any more. A key that can't be read because the iPhone is locked is no reason to stop.
    static func shouldStopAutomaticUSB(
        startedAutomatically: Bool,
        settings: USBSettings,
        connectedPeer: Bool,
        pcCopying: Bool,
        inBackground: Bool,
        servers: [SavedWebDAVServer],
        trust: TrustedPCs
    ) -> Bool {
        guard startedAutomatically, settings.automaticUSB,
              !connectedPeer, !pcCopying, !inBackground else { return false }
        return !servers.contains {
            PhoneWiFiLinkTarget.eligible($0) && trust.allowsRoute($0)
        }
    }

    private func reconcileAutomaticStop(settings: USBSettings = .shared) {
        guard startedAutomatically else { return }
        if Self.shouldStopAutomaticUSB(
            startedAutomatically: startedAutomatically,
            settings: settings,
            connectedPeer: connectedPeer != nil,
            pcCopying: pcCopying,
            inBackground: inBackground,
            servers: wifiLinkCandidates,
            trust: .shared
        ) {
            stop()
        }
    }

    /// USB listens on loopback and still requires the usual credentials. Starting the listener
    /// does not select a PC, approve a pairing or grant access to an additional folder.
    func reconcileUSB(settings: USBSettings) {
        if Self.shouldStartUSB(settings: settings, servers: wifiLinkCandidates, trust: .shared) {
            guard !isRunning, !inBackground else { return }
            do {
                try start()
                startedAutomatically = true
            } catch {
                NXProblem.note(error, doing: .cable, at: .iphone)
                lastError = "USB could not start. Try Start USB Cable Mode."
            }
            return
        }
        reconcileAutomaticStop(settings: settings)
    }

    private func startTrustedLink(settings given: USBSettings? = nil) {
        let settings = given ?? .shared
        reconcileUSB(settings: settings)
        guard WiFiStatus.shared.isOnWiFi,
              let server = TrustedPCs.shared.preferredServer(in: wifiLinkCandidates, lastUsedID: settings.wifiLinkServerID)
        else { return }
        if settings.wifiLinkServerID != server.id { settings.wifiLinkServerID = server.id }
        if !settings.wifiLink { settings.wifiLink = true }
        refreshWiFiLink(settings: settings)
    }

    /// The Wi-Fi link is running (the switch is on and a PC is chosen).
    var wifiLinkActive: Bool { wifiLink != nil }

    // Outbound WebDAV does not use this iPhone's HTTP listener.
    var wifiOutboundReady: Bool {
        if case .ready = wifiLinkState { return true }
        return false
    }

    /// The PC reaches this iPhone over Wi-Fi only (no PC Companion on the cable), so icons show Wi-Fi.
    var pcLinkIsWiFiOnly: Bool { connectedPeer == nil && wifiLinkActive }

    /// The PC can reach this iPhone (over the cable, Wi-Fi or both), so the pairing PIN matters.
    @Published private(set) var isServing = false
    @Published private(set) var reverseReady = false
    var inboundWiFiState: PhoneWiFiLinkState {
        wifiOutboundReady && !isServing ? .connecting : wifiLinkState
    }
    var wifiLinkReady: Bool { wifiOutboundReady && isServing }
    var usbOutboundReady: Bool { connectedPeer != nil && reverseReady }
    var usbLinkReady: Bool { usbOutboundReady && isServing }

    /// Stops USB Cable Mode. The Wi-Fi link keeps running if its switch is on.
    func stop() {
        startedAutomatically = false
        generation &+= 1
        cableWatchTask?.cancel()
        cableWatchTask = nil
        Self.liveTunnel.lock.withLock { Self.liveTunnel.tunnel = nil }
        reverseTunnel?.stop()
        reverseTunnel = nil
        reverseReady = false
        isRunning = false
        reversePort = 0
        localProxyPort = 0
        connectedPeer = nil
        standbyStreams = 0
        lastError = nil
        peerCompanionVersion = nil
        peerCompanionName = nil
        peerCanSelfUpdate = false
        companionUpdateMessage = nil
        stopHTTPServerIfUnused()
    }

    /// Stops USB Cable Mode and the Wi-Fi link.
    func stopAll() {
        wifiLink?.stop()
        wifiLink = nil
        wifiLinkState = .off
        wifiLinkPCName = nil
        stop()
    }

    func regeneratePin() {
        let pin = Self.generateSixDigitPin()
        pairingPin = pin
        pinRotatedAfterWrongTries = false
        httpServer?.updatePin(pin)
    }

    /// Opens a full Fast Companion WebDAVSession routed directly over the Reverse USB Tunnel!
    /// Build 76 review (B76-03): with this iPhone's own grant or the cable session; `pairing` uses the
    /// PC's shared password, which the PC takes for pairing calls.
    func makeUSBWebDAVSession(pairing: Bool = false) async throws -> WebDAVSession {
        guard isRunning else {
            throw ExplorerError("Start USB Cable Mode first.")
        }
        guard reverseReady, let peer = connectedPeer, localProxyPort > 0 else {
            throw ExplorerError("Waiting for NewExplorer Companion on your Windows PC over USB.")
        }
        return try await WebDAVSession.connect(
            url: "http://127.0.0.1:\(localProxyPort)",
            link: .usb,
            auth: .token(pairing ? peer.token : peer.shareToken),
            displayName: "\(peer.pcName) (USB)"
        )
    }

    /// Build 75 (B74-7): a session to the PC the Wi-Fi link goes to, so a diagnostics report shared with
    /// no PC pane open and no cable still holds the PC's sanitized log. Same pinned certificate as the link.
    func makeWiFiLinkWebDAVSession() async throws -> WebDAVSession {
        guard wifiOutboundReady else { throw ExplorerError("The Wi-Fi link to the PC is not connected.", why: .cantConnect) }
        let candidates = wifiLinkCandidates
        guard let server = candidates.first(where: { $0.id == USBSettings.shared.wifiLinkServerID }) ?? candidates.first,
              let auth = SavedWebDAVServers.shared.auth(for: server) else {
            throw ExplorerError("The PC for the Wi-Fi link is not saved on this iPhone.")
        }
        return try await WebDAVSession.connect(url: server.urlString, link: .wifi, auth: auth,
                                               pinnedCertSHA256: server.pinnedCertSHA256, displayName: server.title)
    }

    /// Asks the PC Companion at the other end of the cable for its version.
    func refreshPeerCompanion() async {
        guard usbOutboundReady else { return }
        guard let session = try? await makeUSBWebDAVSession() else { return }
        peerCompanionVersion = session.capabilities.companionVersion
        peerCompanionName = session.capabilities.companionName
        peerCanSelfUpdate = session.capabilities.supportsSelfUpdate
        session.disconnect()
    }

    // MARK: Build 76 (NX076-09): two-sided trust

    /// B76-10: the pairing sync that is running, if any.
    private var trustSyncTask: Task<Void, Never>?

    /// A connection to the PC with this certificate, for its pairing: over the cable when that PC is on
    /// it, else over Wi-Fi with its saved token and certificate. Nil when it can't be reached now.
    func trustSession(for fingerprint: String) async -> WebDAVSession? {
        // B76-03: pairing calls use the PC's shared password, which works even when a grant was revoked.
        if usbOutboundReady, let usb = await Self.connectWithin(Self.trustConnectSeconds, { try await self.makeUSBWebDAVSession(pairing: true) }) {
            if CompanionPeer.same(usb.capabilities.peerID, pinned: fingerprint) { return usb }
            usb.disconnect()
        }
        guard WiFiStatus.shared.isOnWiFi,
              let server = wifiLinkCandidates.first(where: { TrustedPCs.fingerprint(of: $0) == fingerprint }),
              let auth = SavedWebDAVServers.shared.savedAuth(for: server) else { return nil }
        // B76-10: a PC that is off or away is given up on after a few seconds, so the link waits no longer.
        guard let session = await Self.connectWithin(Self.trustConnectSeconds, {
            try await WebDAVSession.connect(url: server.urlString, link: .wifi, auth: auth,
                                            pinnedCertSHA256: server.pinnedCertSHA256, displayName: server.title)
        }) else { return nil }
        guard CompanionPeer.same(session.capabilities.peerID, pinned: fingerprint) else {
            session.disconnect()
            return nil
        }
        return session
    }

    /// Settles each open pairing with its PC: an approval there, a revocation from either side, a request
    /// the PC lost. Runs when the cable connects, when NewExplorer opens or comes back, when PC Connection
    /// opens and when the PC turns the Wi-Fi link away; never during a transfer's pieces. A PC that can't be
    /// reached is left as it is: a revocation here already holds on this iPhone.
    func syncTrust() async {
        // B76-10: a caller that comes while a sync runs waits for it, so whatever starts after `syncTrust()`
        // starts after the pairings were settled.
        if let running = trustSyncTask {
            await running.value
            return
        }
        let task = Task { await self.runTrustSync() }
        trustSyncTask = task
        await task.value
        trustSyncTask = nil
    }

    /// B76-10: how long a pairing check waits for the PC to answer before leaving the pairing as it is.
    static let trustConnectSeconds: UInt64 = 5

    /// B76-10: the session `make` opens, or nil when it fails or takes longer than `seconds`.
    static func connectWithin(_ seconds: UInt64, _ make: @escaping @MainActor () async throws -> WebDAVSession) async -> WebDAVSession? {
        let work = Task { try await make() }
        let timer = Task {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            work.cancel()
        }
        defer { timer.cancel() }
        return try? await work.value
    }

    private func runTrustSync() async {
        var changed = false
        for record in TrustedPCs.shared.needsSync {
            guard let session = await trustSession(for: record.fingerprint) else { continue }
            if await settleTrust(record.fingerprint, with: session) { changed = true }
            session.disconnect()
        }
        if changed { trustChanged() }
    }

    private func settleTrust(_ fingerprint: String, with session: WebDAVSession) async -> Bool {
        let trust = TrustedPCs.shared
        guard session.capabilities.supportsPairing, let record = trust.records[fingerprint],
              let cred = trust.credentials(for: fingerprint) else { return false }
        do {
            var answer: PairingAnswer
            switch record.state {
            case .revokedHere:
                answer = try await session.revokePairing(pairingID: cred.pairingID, key: cred.key)
            case .pending:
                answer = try await session.pairingStatus(pairingID: cred.pairingID, key: cred.key)
                if answer.state == .unknown {
                    // The PC lost the request (it keeps only a few): ask again. It still needs Approve there.
                    answer = try await session.offerPairing(pairingID: cred.pairingID, key: cred.key, identity: .current())
                }
            case .trusted:
                answer = try await session.pairingStatus(pairingID: cred.pairingID, key: cred.key)
            case .legacy, .revoked, .declined:
                return false
            }
            return trust.apply(answer, fingerprint: fingerprint, pairingID: cred.pairingID)
        } catch {
            return false
        }
    }

    /// "Trust this PC": a new pairing, sent to the PC, where it waits for Approve next to the same code.
    func requestTrust(_ server: SavedWebDAVServer) async throws {
        guard let fingerprint = TrustedPCs.fingerprint(of: server) else {
            throw ExplorerError("Add this PC again with its QR code to trust it.")
        }
        guard let session = await trustSession(for: fingerprint) else {
            throw ExplorerError("\(server.title) can't be reached now. Connect the cable, or join the same Wi-Fi as the PC, and open NewExplorer Companion there.", why: .cantConnect)
        }
        defer { session.disconnect() }
        guard session.capabilities.supportsPairing else {
            throw ExplorerError("Update NewExplorer Companion on \(server.title) to 2.0.76 or later to trust it.")
        }
        guard let record = TrustedPCs.shared.beginPairing(for: server),
              let cred = TrustedPCs.shared.credentials(for: fingerprint) else {
            throw ExplorerError("This iPhone couldn't keep the pairing key. Try again.")
        }
        // If the answer is lost, the request stays pending here and is sent again on the next sync.
        let answer = try await session.offerPairing(pairingID: record.pairingID, key: cred.key, identity: .current())
        if answer.state == .outdated {
            throw ExplorerError("Update NewExplorer Companion on \(server.title) to 2.0.76 or later to trust it.")
        }
        if TrustedPCs.shared.apply(answer, fingerprint: fingerprint, pairingID: record.pairingID) { trustChanged() }
    }

    /// "Revoke trust" here: nothing more is accepted from the PC at once, its Wi-Fi link stops and doesn't
    /// start by itself, and the PC is told now if it can be reached, else on the next sync.
    func revokeTrust(_ server: SavedWebDAVServer) {
        TrustedPCs.shared.revoke(server)
        trustChanged()
        Task { await syncTrust() }
    }

    /// "Disconnect" (true) or "Connect" (false) here, for a trusted PC.
    func setTrustDisconnected(_ on: Bool, for server: SavedWebDAVServer) {
        TrustedPCs.shared.setDisconnected(on, for: server)
        trustChanged()
    }

    /// After a pairing changed: the Wi-Fi link to a PC revoked on either side, declined, or disconnected
    /// here stops (also one started by hand), and the link to a trusted PC starts by itself.
    private func trustChanged() {
        let settings = USBSettings.shared
        if settings.wifiLink, let server = wifiLinkCandidates.first(where: { $0.id == settings.wifiLinkServerID }),
           let record = TrustedPCs.shared.record(for: server),
           ([.revokedHere, .revoked, .declined] as [PCTrustState]).contains(record.state) || (record.state == .trusted && record.disconnected) {
            settings.wifiLink = false
            refreshWiFiLink(settings: settings)
        }
        startTrustedLink(settings: settings)
    }

    /// A higher version or a different named build of the same version, offered only on request.
    var pcCompanionUpdateAvailable: Bool {
        guard let bundled = CompanionBundle.bundled, let current = peerCompanionVersion else { return false }
        return bundled.canReplace(version: current, build: peerCompanionName)
    }

    /// Sends the Companion in this app to the PC over USB. The PC checks it, swaps it in and restarts.
    func updatePCCompanion() async {
        guard pcCompanionUpdateAvailable, !companionUpdateBusy, let bundled = CompanionBundle.bundled else { return }
        companionUpdateBusy = true
        // Build 57: a Companion installed in Program Files asks for administrator rights on the PC.
        companionUpdateMessage = "Updating… If the PC shows an administrator prompt, click Yes on the PC."
        defer { companionUpdateBusy = false }
        do {
            let exe = try Data(contentsOf: bundled.url)
            let session = try await makeUSBWebDAVSession()
            let restarting: Bool
            do {
                guard session.capabilities.companionName == peerCompanionName,
                      session.capabilities.companionVersion == peerCompanionVersion else {
                    throw ExplorerError("The PC Companion changed. Check the builds and try again.", why: .changed)
                }
                restarting = try await session.installCompanionUpdate(exe, version: bundled.version, build: bundled.buildName)
                session.disconnect()
            } catch {
                session.disconnect()
                throw error
            }
            guard restarting else {
                companionUpdateMessage = "NewExplorer Companion \(bundled.buildName) is installed. Restart it on the PC."
                return
            }
            companionUpdateMessage = "NewExplorer Companion \(bundled.buildName) is installed. The PC is restarting it…"
            // The new Companion reconnects over the cable by itself; wait for it to answer.
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard isRunning else { return }
                await refreshPeerCompanion()
                if peerCompanionName == bundled.buildName {
                    companionUpdateMessage = "PC Companion updated to \(bundled.buildName)."
                    return
                }
            }
            companionUpdateMessage = "NewExplorer Companion \(bundled.buildName) is installed. If the PC doesn't reconnect, start NewExplorer Companion again on the PC."
        } catch {
            companionUpdateMessage = NXProblem.text(error, doing: .updatePC, at: .pc(.usb))
        }
    }

    nonisolated static func generateSixDigitPin() -> String {
        var bytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let raw = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        return String(format: "%06u", raw % 1_000_000)
    }
}

/// Build 75 (NX075-05): the routes a transfer may move to. The cable when NewExplorer Companion is on it,
/// and Wi-Fi only to a saved PC that is trusted, whose pinned certificate is the PC's peer id and that has a
/// Companion key. The router still checks each one before it is used.
struct USBCompanionRouteSource: CompanionRouteSource {
    /// Build 75 review (FIX-01): the PC has a live connection waiting on the cable. Without one the cable
    /// is not tried at all, so a pulled cable costs nothing instead of an 8-second wait per look.
    var cableStandbyLive: @Sendable () -> Bool = { USBBridgeService.cableStandbyLive() }

    func session(_ link: CompanionLink, peerID: String) async -> WebDAVSession? {
        switch link {
        case .usb:
            guard cableStandbyLive(), await MainActor.run(body: {
                Self.trustedServer(peerID: peerID) != nil
                    && CompanionPeer.same(peerID, pinned: USBBridgeService.shared.connectedPeer?.fingerprint)
            }) else { return nil }
            guard let session = try? await USBBridgeService.shared.makeUSBWebDAVSession() else { return nil }
            guard await MainActor.run(body: { Self.trustedServer(peerID: peerID) != nil }) else {
                session.disconnect()
                return nil
            }
            return session
        case .wifi:
            let found: (SavedWebDAVServer, WebDAVAuth)? = await MainActor.run {
                guard let server = Self.trustedServer(peerID: peerID),
                      let auth = SavedWebDAVServers.shared.auth(for: server) else { return nil }
                return (server, auth)
            }
            guard let found else { return nil }
            return try? await WebDAVSession.connect(url: found.0.urlString, link: .wifi, auth: found.1,
                                                    pinnedCertSHA256: found.0.pinnedCertSHA256, displayName: found.0.title)
        case .away:
            return nil
        }
    }

    func cableIsOut() -> Bool { USBBridgeService.cableIsOut() }
    func cableIsOut(for peerID: String?, entrance: Int?) -> Bool {
        guard let entrance else { return cableIsOut(for: peerID) }
        return USBBridgeService.cableIsOut(entrance: entrance)
    }
    func cableGoesToAnotherPC(than peerID: String?) -> Bool { USBBridgeService.cableGoesToAnotherPC(than: peerID) }

    func trustedOverWiFi(_ session: WebDAVSession) async -> Bool {
        guard let peer = session.capabilities.peerID,
              CompanionPeer.same(peer, pinned: session.pinnedCertSHA256) else { return false }
        return await MainActor.run { Self.trustedServer(peerID: peer) != nil }
    }

    /// Build 76 (NX076-09): a PC trusted on both sides, or trusted by an earlier version and not revoked,
    /// keeps Build 75's route switching. A revoked or declined PC never gets a transfer moved to Wi-Fi.
    @MainActor
    private static func trustedServer(peerID: String) -> SavedWebDAVServer? {
        SavedWebDAVServers.shared.all.first {
            $0.authKind == .token && CompanionPeer.same(peerID, pinned: $0.pinnedCertSHA256)
                && TrustedPCs.shared.allowsRoute($0)
        }
    }
}

/// Build 76 review (B76-11): checks, once per MiB sent, whether the credential a download started with still
/// holds. A PIN always holds (it is checked when the request starts); a PC's pairing key stops holding when
/// this iPhone revokes or disconnects that PC, and the download ends there.
struct NXAccessWatch {
    static let every = 1 << 20
    private let allowed: () -> Bool
    private var since = 0

    init(_ allowed: @escaping () -> Bool) {
        self.allowed = allowed
    }

    /// True when the download must stop: `n` more bytes are ready and the credential no longer holds.
    mutating func ended(after n: Int) -> Bool {
        since += n
        guard since >= Self.every else { return false }
        since = 0
        return !allowed()
    }
}

/// The top line of the USB Cable Mode sheet: says whether the cable, Wi-Fi or neither is on.
enum USBBridgeStatusText {
    static func headline(usbPeer: String?, usbOn: Bool, wifiOn: Bool, wifiReady: Bool, wifiPC: String?) -> String {
        if let usbPeer { return "Connected to \(usbPeer) over USB" }
        if wifiReady { return "Connected to \(wifiPC ?? "your PC") over Wi-Fi" }
        if usbOn { return "USB Cable Mode Active" }
        if wifiOn { return "Connecting to \(wifiPC ?? "your PC") over Wi-Fi…" }
        return "USB Cable Mode Off"
    }

    /// Build 58: what the status icon at the top says (it's no longer a button).
    static func connectionLabel(usbPeer: String?, wifiReady: Bool, wifiPC: String?, pcBrowsing: Bool) -> String {
        if let usbPeer { return "Connected to \(usbPeer) over USB" }
        if wifiReady && pcBrowsing { return "\(wifiPC ?? "Your PC") is browsing this iPhone over Wi-Fi" }
        if wifiReady { return "Connected to \(wifiPC ?? "your PC") over Wi-Fi" }
        return "Not connected to a PC"
    }

    /// The icon for Wi-Fi while the PC is browsing this iPhone, else the plain icon.
    static func icon(usbConnected: Bool, wifiReady: Bool, pcBrowsing: Bool) -> String {
        if !usbConnected && wifiReady && pcBrowsing { return "laptopcomputer.and.iphone" }
        return icon(usbConnected: usbConnected, wifiReady: wifiReady)
    }

    /// The broken chain until the PC is connected: a cable over USB, Wi-Fi over Wi-Fi.
    /// Build 76: no plug anywhere (Amine). Names starting with "conn-" are asset-catalog images, the rest SF Symbols.
    static func icon(usbConnected: Bool, wifiReady: Bool) -> String {
        if usbConnected { return "cable.connector.horizontal" }
        if wifiReady { return "wifi" }
        return ConnectionIndicator.Glyph.off.asset ?? "conn-off"
    }
}

// MARK: - USB Cable Mode Sheet UI

/// Build 76 (NX076-09): what PC Connection says about this iPhone's trust in one PC.
enum PCTrustCaption {
    static func text(record: PCTrustRecord?, pcName: String, onWiFi: Bool, linkPC: Bool, linkState: PhoneWiFiLinkState) -> String {
        guard let record else { return "Not trusted: this PC can browse the iPhone only with the PIN." }
        switch record.state {
        case .pending:
            return "Check that NewExplorer Companion on \(pcName) shows this code, then approve it there. Waiting for the PC."
        case .legacy:
            return "Trusted by an earlier version · awaiting confirmation. Trust now needs both sides: choose Trust this PC, then approve it on the PC."
        case .revokedHere:
            if record.cancelledRequest {
                return "Request cancelled here. The PC is told when it can be reached. Trust this PC asks again."
            }
            return "Revoked here · confirmation pending. The PC is told when it can be reached; nothing is accepted from it meanwhile."
        case .revoked:
            if record.cancelledRequest { return "Request cancelled. Trust this PC asks again." }
            return record.revokedBy == "pc" ? "Revoked on the PC. Trust this PC asks again." : "Revoked here. Trust this PC asks again."
        case .declined:
            return "The PC declined. Trust this PC asks again."
        case .trusted:
            if record.disconnected { return "Disconnected here. The PC needs the PIN until you choose Connect." }
            if record.pcPaused { return "Disconnected on the PC. Choose Connect for this iPhone in NewExplorer Companion." }
            guard onWiFi else { return WiFiStatus.notOnWiFiMessage }
            guard linkPC else { return "Trusted on both sides. Connects over Wi-Fi when NewExplorer opens." }
            switch linkState {
            case .off, .connecting:
                return "Connecting over Wi-Fi…"
            case .ready:
                return "Connected over Wi-Fi. The PC can browse this iPhone with no PIN."
            case let .failed(message):
                return message
            }
        }
    }
}

/// A part of PC Connection with its heading. A plain list keeps the heading at the top while the rows scroll under it. In the
/// new design it has no ground there, so "Your PCs" lay on the name of a PC. From iOS 27 on the heading scrolls along.
private struct PCSection<Rows: View>: View {
    let title: String
    @ViewBuilder let rows: Rows

    var body: some View {
        if #available(iOS 27, *) {
            Section {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 10)
                    .accessibilityAddTraits(.isHeader)
                    .listRowSeparator(.hidden)
                rows
            }
        } else {
            Section(title) { rows }
        }
    }
}

struct USBModeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var bridge = USBBridgeService.shared
    @ObservedObject private var settings = USBSettings.shared
    @ObservedObject private var savedServers = SavedWebDAVServers.shared
    @ObservedObject private var trusted = TrustedPCs.shared
    let openInPane: (String, WebDAVSession) -> Void

    @State private var connectingPane: String?
    @State private var errorMessage: String?
    @State private var copiedPin = false
    @State private var scanningPC = false
    @State private var scannedPC: CompanionPairingCode?
    @State private var pairingPC = false
    /// Build 76 (NX076-09): the PC whose "Trust this PC" request is being sent.
    @State private var askingTrust: String?
    /// Build 76 (NX076-09): the PC waiting for the one Revoke trust confirmation.
    @State private var revokeTarget: SavedWebDAVServer?

    var body: some View {
        NavigationStack {
            // Build 59: one full-height glass sheet; sections are split by lines, not grey cards.
            List {
                Group {
                PCSection(title: "Status") {
                    HStack(spacing: 12) {
                        Group {
                            if statusIcon.hasPrefix("conn-") {
                                Image(statusIcon)
                                    .renderingMode(.template)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 28, height: 28)
                            } else {
                                Image(systemName: statusIcon)
                                    .font(.title2)
                            }
                        }
                        .foregroundStyle(statusColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(statusHeadline)
                                .font(.headline)
                            Text(statusSubtitle)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    Toggle("Start USB automatically for trusted PCs", isOn: $settings.automaticUSB)
                        .accessibilityIdentifier("usb-automatic")
                        .onChange(of: settings.automaticUSB) { _, on in
                            if on { bridge.startTrustedLinkIfPossible(settings: settings) }
                        }
                    if bridge.isRunning {
                        Button(role: .destructive) {
                            settings.automaticUSB = false
                            bridge.stop()
                        } label: { Text("Stop USB Cable Mode").redWord() }
                        .accessibilityIdentifier("usb-stop-button")
                    } else {
                        Button {
                            startBridge()
                        } label: {
                            Label("Start USB Cable Mode", systemImage: "cable.connector")
                                .fontWeight(.semibold)
                        }
                        .accessibilityIdentifier("usb-start-button")
                    }
                }

                if bridge.pcTransfer != nil || !bridge.pcSaves.isEmpty {
                    PCSection(title: "PC transfer") {
                        if let snapshot = bridge.pcTransfer { USBPCTransferBar(snapshot: snapshot) }
                        ForEach(bridge.pcSaves) { USBPCTransferBar(snapshot: $0.snapshot, save: $0) }
                    }
                }
                if bridge.isServing {
                    PCSection(title: "PIN for other PC apps") {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Pairing PIN")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(bridge.formattedPin)
                                    .font(.system(size: 30, weight: .bold, design: .monospaced))
                                    .accessibilityIdentifier("usb-pairing-pin")
                            }
                            Spacer()
                            Button {
                                UIPasteboard.general.string = bridge.pairingPin
                                copiedPin = true
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                                    copiedPin = false
                                }
                            } label: {
                                Label(copiedPin ? "Copied" : "Copy", systemImage: copiedPin ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .onPaleWords()
                            Button {
                                bridge.regeneratePin()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .onPaleWords()
                            .accessibilityLabel("Generate new PIN")
                        }
                        .padding(.vertical, 4)
                        if bridge.pinRotatedAfterWrongTries {
                            Label("Too many wrong PINs were tried, so iPhone made a new PIN.", systemImage: "exclamationmark.shield")
                                .font(.footnote)
                                .foregroundStyle(Seaglass.orange)
                                .accessibilityIdentifier("usb-pin-rotated-notice")
                        }
                        Text("A trusted PC (below) needs no PIN. This PIN is only for a PC you don't trust, or for other PC apps such as WinSCP or rclone.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if bridge.isRunning {
                    PCSection(title: "Browse the PC on this iPhone") {
                        if bridge.usbOutboundReady, let peer = bridge.connectedPeer {
                            HStack {
                                Label("\(peer.pcName) ready over USB", systemImage: "laptopcomputer")
                                    .foregroundStyle(Seaglass.green)
                                Spacer()
                                Text("\(bridge.standbyStreams) streams")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                openUSBComputer(in: "A")
                            } label: {
                                HStack {
                                    Label("Open \(peer.pcName) in Pane A", systemImage: "bolt.horizontal.circle")
                                    if connectingPane == "A" { Spacer(); ProgressView() }
                                }
                            }
                            .disabled(connectingPane != nil)
                            .accessibilityIdentifier("usb-open-pane-a")

                            Button {
                                openUSBComputer(in: "B")
                            } label: {
                                HStack {
                                    Label("Open \(peer.pcName) in Pane B", systemImage: "bolt.horizontal.circle")
                                    if connectingPane == "B" { Spacer(); ProgressView() }
                                }
                            }
                            .disabled(connectingPane != nil)
                            .accessibilityIdentifier("usb-open-pane-b")

                            if bridge.pcCompanionUpdateAvailable, let bundled = CompanionBundle.bundled {
                                if bridge.peerCanSelfUpdate {
                                    Button {
                                        Task { await bridge.updatePCCompanion() }
                                    } label: {
                                        HStack {
                                            Label("Update PC Companion from \(bridge.peerCompanionName ?? "") to \(bundled.buildName)", systemImage: "arrow.down.circle")
                                            if bridge.companionUpdateBusy { Spacer(); ProgressView() }
                                        }
                                    }
                                    .disabled(bridge.companionUpdateBusy || connectingPane != nil)
                                    .accessibilityIdentifier("usb-update-companion")
                                } else {
                                    Text("NewExplorer Companion \(bridge.peerCompanionVersion ?? "") on this PC is older than \(bundled.buildName). Replace it once with \(bundled.buildName) from GitHub; after that, NewExplorer updates it over USB.")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let message = bridge.companionUpdateMessage {
                                Text(message)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .accessibilityIdentifier("usb-update-companion-message")
                            }
                        } else {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Waiting for NewExplorer Companion on your Windows PC…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                PCSection(title: "Your PCs") { wifiLinkRows }

                PCSection(title: "iPhone Locations Shared with the PC") {
                    Toggle("Photos & Albums", isOn: $settings.sharePhotos)
                    Toggle("App files", isOn: $settings.shareAppFiles)
                    Toggle("On My iPhone (granted folders)", isOn: $settings.shareOnMyIPhone)
                    Toggle("iCloud Drive (granted folders)", isOn: $settings.shareICloudDrive)
                    Text(settings.wifiLink
                         ? "Reachable through the USB cable, and over Wi-Fi only by your trusted PC, through an encrypted connection this iPhone makes to it. Nothing listens on Wi-Fi. Keep NewExplorer open during transfers."
                         : "Only reachable through your physical USB cable (127.0.0.1 loopback — never exposed on Wi-Fi). Keep NewExplorer open during transfers.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage = errorMessage ?? bridge.lastError {
                    Section {
                        Text(errorMessage).foregroundStyle(Seaglass.red).font(.callout)
                    }
                }
                }
                .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .navigationTitle("PC Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $scanningPC, onDismiss: pairScannedPC) {
                CompanionQRScanSheet { code in scannedPC = code }
            }
            // Build 76 (NX076-09): opening PC Connection settles each pairing with its PC.
            .task { await bridge.syncTrust() }
        }
        .presentationBackground(Seaglass.glass(reduceTransparency))
    }

    /// Saves the PC from its QR code. Build 76 (NX076-09): that alone doesn't trust it.
    private func pairScannedPC() {
        guard let code = scannedPC else { return }
        scannedPC = nil
        errorMessage = nil
        pairingPC = true
        NXDiagnostics.asOne { Task {
            defer { pairingPC = false }
            do {
                _ = try await CompanionPairing.pair(code)
            } catch {
                errorMessage = NXProblem.text(error, doing: .pair, at: .pc(nil))
            }
        } }
    }

    /// Build 58: one row per saved PC. Build 76 (NX076-09): each row says how this iPhone's trust in the PC
    /// stands, with what can be done: Trust this PC (the PC approves it next to the same code), Disconnect or
    /// Connect, Revoke trust (one confirmation), and Forget once it is no longer trusted.
    @ViewBuilder
    private var wifiLinkRows: some View {
        let candidates = bridge.wifiLinkCandidates
        ForEach(candidates) { server in
            trustRow(server)
                .swipeActions {
                    if canForget(server) {
                        Button("Forget", role: .destructive) { forget(server) }
                    }
                }
                .contextMenu {
                    if canForget(server) {
                        Button("Forget this PC", systemImage: "trash", role: .destructive) { forget(server) }
                    }
                }
        }
        .onChange(of: savedServers.all) { _, _ in
            bridge.refreshWiFiLink()
            bridge.startTrustedLinkIfPossible()
        }
        Button {
            scanningPC = true
        } label: {
            HStack {
                Label(candidates.isEmpty ? "Add your PC: scan its QR code" : "Add another PC", systemImage: "qrcode.viewfinder")
                if pairingPC { Spacer(); ProgressView() }
            }
        }
        .disabled(pairingPC)
        .accessibilityIdentifier("usb-wifi-link-scan")
        Text(candidates.isEmpty
             ? "Open NewExplorer Companion on the PC and scan the QR code in its Settings, under Pair over Wi-Fi."
             : "A trusted PC reaches this iPhone with no PIN, over the cable or through an encrypted Wi-Fi connection this iPhone makes to it. Trust needs both sides: ask here, then approve on the PC when it shows the same code. Keep NewExplorer open. This iPhone's ID: \(NXShortID.of(PhoneWiFiLinkIdentity.current().id)), which the PC shows beside this iPhone's name when two iPhones have the same name.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func trustRow(_ server: SavedWebDAVServer) -> some View {
        let record = trusted.record(for: server)
        // Build 76 review (B76-17): two PCs with the same name each show their ID, which the PC shows in
        // Settings → Connections.
        let tag = NXShortID.tag(name: server.title, id: TrustedPCs.fingerprint(of: server) ?? "",
                                names: bridge.wifiLinkCandidates.map(\.title))
        VStack(alignment: .leading, spacing: 6) {
            Text(tag.map { "\(server.title) · \($0)" } ?? server.title)
            Text(trustCaption(for: server))
                .font(.footnote)
                .foregroundStyle(linkFailed(for: server) || record?.pcPaused == true ? Seaglass.orange : .secondary)
                .accessibilityIdentifier("usb-wifi-link-status")
            if let code = trusted.code(for: server) {
                Text("\(code.prefix(3)) \(code.suffix(3))")
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .accessibilityLabel("Pairing code \(code.map(String.init).joined(separator: " "))")
                    .accessibilityIdentifier("pc-trust-code")
            }
            HStack(spacing: 18) {
                switch record?.state {
                case .trusted?:
                    Button(record?.disconnected == true ? "Connect" : "Disconnect") {
                        bridge.setTrustDisconnected(record?.disconnected != true, for: server)
                    }
                        .accessibilityIdentifier("pc-trust-disconnect")
                    Button(role: .destructive) { revokeTarget = server } label: { Text("Revoke trust").redWord() }
                        .accessibilityIdentifier("pc-trust-revoke")
                        // Build 81: at the button, because since iOS 26 a question points to the view it belongs to.
                        .confirmationDialog("Revoke trust for \(server.title)?",
                                            isPresented: Binding(get: { revokeTarget?.id == server.id }, set: { if !$0 { revokeTarget = nil } }),
                                            titleVisibility: .visible) {
                            Button("Revoke trust", role: .destructive) {
                                bridge.revokeTrust(server)
                                revokeTarget = nil
                            }
                            .accessibilityIdentifier("pc-trust-revoke-confirm")
                            Button("Cancel", role: .cancel) { revokeTarget = nil }
                        } message: {
                            Text(revokeMessage(for: server))
                        }
                case .pending?:
                    Button("Check again") { Task { await bridge.syncTrust() } }
                        .accessibilityIdentifier("pc-trust-check")
                    Button(role: .destructive) { bridge.revokeTrust(server) } label: { Text("Cancel request").redWord() }
                        .accessibilityIdentifier("pc-trust-cancel")
                case .revokedHere? where record?.cancelledRequest != true:
                    Button(role: .destructive) { forget(server) } label: { Text("Forget").redWord() }
                        .accessibilityIdentifier("pc-trust-forget")
                default:
                    Button {
                        ask(server)
                    } label: {
                        HStack(spacing: 6) {
                            Text("Trust this PC")
                            if askingTrust == server.id { ProgressView() }
                        }
                    }
                    .disabled(askingTrust != nil)
                    .accessibilityIdentifier("pc-trust-ask")
                    if record != nil {
                        Button(role: .destructive) { forget(server) } label: { Text("Forget").redWord() }
                            .accessibilityIdentifier("pc-trust-forget")
                    }
                }
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("pc-trust-row")
    }

    private func ask(_ server: SavedWebDAVServer) {
        errorMessage = nil
        askingTrust = server.id
        NXDiagnostics.asOne { Task {
            defer { askingTrust = nil }
            do {
                try await bridge.requestTrust(server)
            } catch {
                errorMessage = NXProblem.text(error, doing: .trust, at: .pc(nil))
            }
        } }
    }

    /// No longer trusted (or never): the saved PC and its entry can go.
    private func canForget(_ server: SavedWebDAVServer) -> Bool {
        guard let state = trusted.record(for: server)?.state else { return true }
        return state != .trusted && state != .pending
    }

    private func forget(_ server: SavedWebDAVServer) {
        guard canForget(server) else { return }
        trusted.forget(server)
        if settings.wifiLinkServerID == server.id, settings.wifiLink {
            settings.wifiLink = false
            bridge.refreshWiFiLink()
        }
        savedServers.forget(server)
    }

    private func revokeMessage(for server: SavedWebDAVServer) -> String {
        let name = server.title
        var text = "\(name) can no longer reach this iPhone without the PIN, and the Wi-Fi link to it stops. The PC is told as soon as it can be reached."
        if bridge.holdsWakeToken {
            text += " A transfer is running now: if the PC is copying to or from this iPhone, it stops."
        }
        text += " The PC's shared folder stays saved here until you forget the PC."
        return text
    }

    private func isLinkPC(_ server: SavedWebDAVServer) -> Bool {
        bridge.wifiLinkActive && settings.wifiLinkServerID == server.id
    }

    private func linkFailed(for server: SavedWebDAVServer) -> Bool {
        isLinkPC(server) && wifiLinkFailed
    }

    private func trustCaption(for server: SavedWebDAVServer) -> String {
        PCTrustCaption.text(record: trusted.record(for: server), pcName: server.title,
                            onWiFi: WiFiStatus.shared.isOnWiFi, linkPC: isLinkPC(server), linkState: bridge.inboundWiFiState)
    }

    private var wifiLinkFailed: Bool {
        if case .failed = bridge.wifiLinkState { return true }
        return false
    }

    private var wifiReady: Bool { bridge.wifiLinkReady }

    private var statusHeadline: String {
        USBBridgeStatusText.headline(usbPeer: bridge.usbLinkReady ? bridge.connectedPeer?.pcName : nil,
                                     usbOn: bridge.isRunning,
                                     wifiOn: bridge.wifiLinkActive,
                                     wifiReady: wifiReady,
                                     wifiPC: bridge.wifiLinkPCName)
    }

    private var statusSubtitle: String {
        if (bridge.isRunning && (!bridge.isServing || !bridge.reverseReady)) ||
            (bridge.wifiLinkActive && !bridge.isServing) {
            return "Reconnecting to Companion…"
        }
        if bridge.usbLinkReady {
            return "Wired USB-C active · Wi-Fi not required · Screen stays awake while copying"
        }
        if bridge.isRunning {
            return "Listening on USB (loopback only) · Screen stays awake while copying"
        }
        if bridge.wifiLinkActive {
            return "Wi-Fi only · USB is off · Screen stays awake while copying"
        }
        return "Connect your iPhone and Windows PC with a USB-C cable."
    }

    private var statusIcon: String { USBBridgeStatusText.icon(usbConnected: bridge.usbLinkReady, wifiReady: wifiReady) }

    private var statusColor: Color { bridge.usbLinkReady || wifiReady ? Seaglass.green : .secondary }

    private func startBridge() {
        errorMessage = nil
        do {
            try bridge.start()
        } catch {
            errorMessage = NXProblem.text(error, doing: .cable, at: .iphone)
        }
    }

    private func openUSBComputer(in paneLabel: String) {
        errorMessage = nil
        connectingPane = paneLabel
        NXDiagnostics.asOne { Task {
            defer { connectingPane = nil }
            do {
                let session = try await bridge.makeUSBWebDAVSession()
                openInPane(paneLabel, session)
                dismiss()
            } catch {
                errorMessage = NXProblem.text(error, doing: .connect, at: .pc(.usb))
            }
        } }
    }
}

#if DEBUG
extension USBBridgeService {
    /// For the pictures of every screen: a PC on the cable and over Wi-Fi, or USB Cable Mode after an error. Nothing runs.
    func showForScreens(_ kind: String) {
        if kind == "error" {
            lastError = "USB Cable Mode couldn’t start because another app uses its port on this iPhone. Close that app, or restart the iPhone, then start USB Cable Mode again."
            return
        }
        isRunning = true
        isServing = true
        reverseReady = true
        pairingPin = "482913"
        connectedPeer = USBPeerInfo(pcName: DebugScreens.pcName, token: "")
        standbyStreams = 6
        peerCompanionVersion = SettingsView.version
        wifiLinkState = .ready(6)
        wifiLinkPCName = DebugScreens.pcName
    }

    /// A copy that was started on the PC and a save to the PC with its own Cancel, both standing still.
    func showTransferForScreens() {
        pcTransfer = DebugScreens.pcSnapshot(direction: "PC to iPhone", state: "copying")
        if let save = DebugScreens.pcSnapshot(direction: "iPhone to PC", state: "verifying") {
            pcSaves = [USBPCSaves.Row(snapshot: save, line: save.phaseText, canCancel: true, cancelling: false,
                                      canHide: false, awake: true)]
        }
    }
}
#endif

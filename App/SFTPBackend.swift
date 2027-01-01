import Citadel
import CryptoKit
import Foundation
import NIOCore
import NIOSSH
import Security
import SwiftUI
import UniformTypeIdentifiers

enum SFTPAuthKind: String, Codable, CaseIterable, Identifiable {
    case password
    case privateKey

    var id: String { rawValue }
    var title: String { self == .password ? "Password" : "SSH Key" }
}

struct SavedSFTPServer: Codable, Hashable, Identifiable {
    let host: String
    let port: Int
    let user: String
    let authKind: SFTPAuthKind
    var hostPublicKey: String
    var fingerprint: String
    var displayName: String? = nil

    var id: String { "\(user.lowercased())@\(host.lowercased()):\(port)" }
    var title: String {
        let base = displayName?.isEmpty == false ? displayName! : host
        return port == 22 ? "\(user)@\(base)" : "\(user)@\(base):\(port)"
    }
}

enum SFTPAuth: Sendable {
    case password(String)
    case privateKey(pem: String, passphrase: String?)

    var kind: SFTPAuthKind { if case .password = self { return .password } else { return .privateKey } }
    var secret: String {
        switch self {
        case let .password(password): return password
        case let .privateKey(pem, _): return pem
        }
    }
    var passphrase: String? { if case let .privateKey(_, passphrase) = self { return passphrase } else { return nil } }
}

struct SFTPHostKeyChallenge: Error, Equatable {
    let host: String
    let port: Int
    let openSSHPublicKey: String
    let algorithm: String
    let fingerprint: String
    let isMismatch: Bool
}

private struct SFTPHostKeyRejectedError: NXOwnError {
    var nxWord: String { "ssh_key" }
    var nxWhy: NXWhy? { .otherKey }
}

enum SFTPKeyTools {
    // Computes standard OpenSSH SHA256:<base64> fingerprint matching `ssh-keygen -lf`.
    static func fingerprint(for openSSHPublicKey: String) -> String {
        let parts = openSSHPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count >= 2, let keyBlob = Data(base64Encoded: String(parts[1])) else {
            let digest = SHA256.hash(data: Data(openSSHPublicKey.utf8))
            return "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        }
        let digest = SHA256.hash(data: keyBlob)
        return "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    static func algorithm(for openSSHPublicKey: String) -> String {
        let first = openSSHPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).first
        return first.map(String.init) ?? "ssh-key"
    }

    static func makeAuthMethod(username: String, auth: SFTPAuth) throws -> SSHAuthenticationMethod {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        switch auth {
        case let .password(password):
            return .passwordBased(username: cleanUser, password: password)
        case let .privateKey(pem, passphrase):
            let trimmed = pem.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ExplorerError("Paste or import an OpenSSH private key.") }
            let passData: Data? = (passphrase?.isEmpty == false) ? Data(passphrase!.utf8) : nil
            if let detected = try? SSHKeyDetection.detectPrivateKeyType(from: trimmed) {
                switch detected {
                case .ed25519:
                    let key = try Curve25519.Signing.PrivateKey(sshEd25519: trimmed, decryptionKey: passData)
                    return .ed25519(username: cleanUser, privateKey: key)
                case .rsa:
                    let key = try Insecure.RSA.PrivateKey(sshRsa: trimmed, decryptionKey: passData)
                    return .rsa(username: cleanUser, privateKey: key)
                case .ecdsaP256:
                    let key = try P256.Signing.PrivateKey(pemRepresentation: trimmed)
                    return .p256(username: cleanUser, privateKey: key)
                case .ecdsaP384:
                    let key = try P384.Signing.PrivateKey(pemRepresentation: trimmed)
                    return .p384(username: cleanUser, privateKey: key)
                case .ecdsaP521:
                    let key = try P521.Signing.PrivateKey(pemRepresentation: trimmed)
                    return .p521(username: cleanUser, privateKey: key)
                default:
                    break
                }
            }
            // Fallback attempts across supported formats.
            if let key = try? Curve25519.Signing.PrivateKey(sshEd25519: trimmed, decryptionKey: passData) {
                return .ed25519(username: cleanUser, privateKey: key)
            }
            if let key = try? Insecure.RSA.PrivateKey(sshRsa: trimmed, decryptionKey: passData) {
                return .rsa(username: cleanUser, privateKey: key)
            }
            if let key = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) {
                return .p256(username: cleanUser, privateKey: key)
            }
            if let key = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) {
                return .p384(username: cleanUser, privateKey: key)
            }
            if let key = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) {
                return .p521(username: cleanUser, privateKey: key)
            }
            throw ExplorerError("Couldn’t read the SSH private key. Check that it is an Ed25519, RSA, or ECDSA key and that any passphrase is correct.")
        }
    }
}

private final class SFTPHostKeyVerifier: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let expected: NIOSSHPublicKey?
    private let lock = NSLock()
    private var observed: NIOSSHPublicKey?

    init(expected: NIOSSHPublicKey?) {
        self.expected = expected
    }

    var observedKey: NIOSSHPublicKey? {
        lock.lock(); defer { lock.unlock() }
        return observed
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        lock.lock()
        observed = hostKey
        lock.unlock()
        // Never send credentials unless the host key exactly matches a pinned key.
        if let expected, hostKey == expected {
            validationCompletePromise.succeed(())
        } else {
            validationCompletePromise.fail(SFTPHostKeyRejectedError())
        }
    }
}

@MainActor
final class SavedSFTPServers: ObservableObject {
    static let shared = SavedSFTPServers()
    nonisolated static let storeKey = "savedSFTPServers.v1"

    private let defaults: UserDefaults
    private let secrets: any SecretStore
    @Published private(set) var all: [SavedSFTPServer] = []

    init(defaults: UserDefaults = .standard, secrets: any SecretStore = KeychainStore.sftp) {
        self.defaults = defaults
        self.secrets = secrets
        if let data = defaults.data(forKey: Self.storeKey),
           let list = try? JSONDecoder().decode([SavedSFTPServer].self, from: data) {
            var seen = Set<String>()
            all = list.filter { seen.insert($0.id).inserted }
        }
    }

    @discardableResult
    func remember(_ server: SavedSFTPServer, secret: String, passphrase: String? = nil) -> Bool {
        let stored = secrets.set(secret, account: server.id + ".secret")
        if let passphrase, !passphrase.isEmpty {
            _ = secrets.set(passphrase, account: server.id + ".passphrase")
        } else {
            secrets.remove(account: server.id + ".passphrase")
        }
        all.removeAll { $0.id == server.id }
        all.append(server)
        all.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        persist()
        return stored
    }

    func auth(for server: SavedSFTPServer) -> SFTPAuth? {
        guard let secret = secrets.get(account: server.id + ".secret") else { return nil }
        switch server.authKind {
        case .password:
            return .password(secret)
        case .privateKey:
            return .privateKey(pem: secret, passphrase: secrets.get(account: server.id + ".passphrase"))
        }
    }

    func forget(_ server: SavedSFTPServer) {
        secrets.remove(account: server.id + ".secret")
        secrets.remove(account: server.id + ".passphrase")
        all.removeAll { $0.id == server.id }
        persist()
        ServersOnPCs.shared.forgot(SavedServer.id(server))
    }

    /// The person trusts the server's new key. Its saved password or private key stays as it is.
    func setHostKey(_ openSSHPublicKey: String, of server: SavedSFTPServer) {
        guard let index = all.firstIndex(where: { $0.id == server.id }) else { return }
        all[index].hostPublicKey = openSSHPublicKey
        all[index].fingerprint = SFTPKeyTools.fingerprint(for: openSSHPublicKey)
        persist()
    }

    func match(_ session: SFTPSession) -> SavedSFTPServer? {
        all.first { $0.id == session.serverID }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: Self.storeKey) }
    }
}

// First-class SFTP session used by Location.sftp(session, path).
final class SFTPSession: @unchecked Sendable {
    let host: String
    let port: Int
    let user: String
    let hostPublicKey: String
    let homePath: String
    let displayName: String
    private let auth: SFTPAuth
    private let stateLock = NSLock()
    private var ssh: SSHClient?
    private var sftp: SFTPClient?

    var serverID: String { "\(user.lowercased())@\(host.lowercased()):\(port)" }

    private init(host: String, port: Int, user: String, hostPublicKey: String, auth: SFTPAuth,
                 displayName: String, ssh: SSHClient, sftp: SFTPClient, homePath: String) {
        self.host = host
        self.port = port
        self.user = user
        self.hostPublicKey = hostPublicKey
        self.auth = auth
        self.displayName = displayName
        self.ssh = ssh
        self.sftp = sftp
        self.homePath = homePath
    }

    deinit {
        let client = ssh
        Task { try? await client?.close() }
    }

    // Verifies the server's host key BEFORE sending credentials.
    // Throws SFTPHostKeyChallenge if no pinned key was supplied or if the server's key changed.
    static func connect(host: String, port: Int, user: String, auth: SFTPAuth,
                        pinnedHostKey: String?, displayName: String? = nil) async throws -> SFTPSession {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanUser.isEmpty else {
            throw ExplorerError("Enter a server address and username.")
        }
        guard (1...65535).contains(port) else {
            throw ExplorerError("Enter a port from 1 to 65535.")
        }
        #if DEBUG
        try DebugScreens.hostKey(host: cleanHost, port: port)
        #endif
        let expected: NIOSSHPublicKey?
        let trimmedKey = pinnedHostKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedKey.isEmpty {
            expected = try NIOSSHPublicKey(openSSHPublicKey: trimmedKey)
        } else {
            expected = nil
        }

        // Validate auth format up-front before touching the network (when we have a pinned key).
        let method: SSHAuthenticationMethod
        if expected != nil {
            method = try SFTPKeyTools.makeAuthMethod(username: cleanUser, auth: auth)
        } else {
            // Host key probe only — never transmit real credentials on an unpinned handshake.
            method = .passwordBased(username: cleanUser, password: "")
        }

        let verifier = SFTPHostKeyVerifier(expected: expected)
        let client: SSHClient
        do {
            client = try await SSHClient.connect(
                host: cleanHost,
                port: port,
                authenticationMethod: method,
                hostKeyValidator: .custom(verifier),
                reconnect: .never
            )
        } catch {
            // Only another key is a question about the key. After the expected one the server has refused the login, or the line broke.
            if let observed = verifier.observedKey, observed != expected {
                let openSSH = String(openSSHPublicKey: observed)
                throw SFTPHostKeyChallenge(
                    host: cleanHost,
                    port: port,
                    openSSHPublicKey: openSSH,
                    algorithm: SFTPKeyTools.algorithm(for: openSSH),
                    fingerprint: SFTPKeyTools.fingerprint(for: openSSH),
                    isMismatch: expected != nil
                )
            }
            switch error {
            case SSHClientError.allAuthenticationOptionsFailed:
                throw ExplorerError("Authentication failed. Check your username and \(auth.kind == .password ? "password" : "SSH key").", why: .wrongPassword)
            case SSHClientError.unsupportedPasswordAuthentication:
                throw ExplorerError("This server doesn’t accept passwords. Use an SSH key.", why: .unsupported)
            case SSHClientError.unsupportedPrivateKeyAuthentication:
                throw ExplorerError("This server doesn’t accept SSH keys. Use a password.", why: .unsupported)
            default:
                throw error
            }
        }

        do {
            let sftp = try await client.openSFTP()
            let home = (try? await sftp.getRealPath(atPath: ".")) ?? "/"
            let label = (displayName?.isEmpty == false ? displayName! : cleanHost)
            return SFTPSession(host: cleanHost, port: port, user: cleanUser, hostPublicKey: trimmedKey,
                               auth: auth, displayName: label, ssh: client, sftp: sftp, homePath: home)
        } catch {
            try? await client.close()
            throw error
        }
    }

    private func currentSFTP() -> SFTPClient? {
        stateLock.lock(); defer { stateLock.unlock() }
        return sftp
    }

    private func reconnect() async throws -> SFTPClient {
        let key = try NIOSSHPublicKey(openSSHPublicKey: hostPublicKey)
        let method = try SFTPKeyTools.makeAuthMethod(username: user, auth: auth)
        let newSSH = try await SSHClient.connect(
            host: host,
            port: port,
            authenticationMethod: method,
            hostKeyValidator: .trustedKeys([key]),
            reconnect: .never
        )
        do {
            let newSFTP = try await newSSH.openSFTP()
            let oldSSH: SSHClient? = stateLock.withLock {
                let previous = ssh
                ssh = newSSH
                sftp = newSFTP
                return previous
            }
            Task { try? await oldSSH?.close() }
            return newSFTP
        } catch {
            try? await newSSH.close()
            throw error
        }
    }

    func withClient<T>(_ body: (SFTPClient) async throws -> T) async throws -> T {
        let client: SFTPClient
        if let existing = currentSFTP() {
            client = existing
        } else {
            client = try await reconnect()
        }
        do {
            return try await body(client)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Do not reconnect on normal SFTP status errors (like permission denied / not found).
            if case SFTPError.errorStatus = error { throw error }
            // Build 75 review (MED-10): a media answer (not streamable, file changed) isn't a broken SSH link.
            if error is SFTPMessage.Status || error is ExplorerError || error is RemoteMediaError { throw error }
            let fresh = try await reconnect()
            return try await body(fresh)
        }
    }

    /// Build 84: a status is the server's own answer. Everything else means that nobody knows what has happened.
    static func isAnswer(_ error: Error) -> Bool {
        let status: SFTPMessage.Status
        if let own = error as? SFTPMessage.Status { status = own }
        else if case let SFTPError.errorStatus(inner) = error { status = inner }
        else { return false }
        return status.errorCode != .noConnection && status.errorCode != .connectionLost
    }

    /// Build 84: one request, sent once, for a Replace. `withClient` sends it again after a new connection. Here only the next
    /// request gets the new connection.
    private func once(_ body: (SFTPClient) async throws -> Void) async -> ServerReply {
        let client: SFTPClient
        if let existing = currentSFTP() {
            client = existing
        } else {
            // Nothing is sent without a connection, but only a look can say what is there.
            guard let fresh = try? await reconnect() else { return ServerReply(.noAnswer(inPart: false)) }
            client = fresh
        }
        do {
            try await body(client)
            return ServerReply(.done)
        } catch {
            if Self.isAnswer(error) { return ServerReply(.refused) }
            stateLock.withLock { if sftp === client { sftp = nil } }
            return ServerReply(.noAnswer(inPart: false))
        }
    }

    /// A look at the name itself. A link is told as a link, also when it leads nowhere.
    func look(atPath path: String) async -> ServerSight {
        do {
            return .thing(Self.look(of: try await withClient { try await $0.getLinkAttributes(at: path) }))
        } catch {
            let code = (error as? SFTPMessage.Status)?.errorCode
            return code == .noSuchFile ? .nothing : .noAnswer
        }
    }

    static func look(of attributes: SFTPFileAttributes) -> ServerLook {
        let kind: ServerLook.Kind
        switch (attributes.permissions ?? 0) & 0o170000 {
        case 0o040000: kind = .folder
        // A server that doesn't tell the kind has files here, as in the list.
        case 0, 0o100000: kind = .file
        // Neither a file nor a folder: nothing here touches it.
        default: kind = .link
        }
        return ServerLook(kind: kind, size: kind == .folder ? nil : attributes.size.map { Int64(min($0, UInt64(Int64.max))) },
                          date: attributes.accessModificationTime?.modificationTime.timeIntervalSince1970)
    }

    /// Without overwriting anything.
    func renameOnce(at oldPath: String, to newPath: String) async -> ServerReply {
        await once { try await $0.rename(at: oldPath, to: newPath) }
    }

    /// SFTP's own deletion of a file. It leaves a folder alone.
    func removeFileOnce(at path: String) async -> ServerReply {
        await once { try await $0.remove(at: path) }
    }

    func disconnect() async {
        let client: SSHClient? = stateLock.withLock {
            let previous = ssh
            ssh = nil
            sftp = nil
            return previous
        }
        try? await client?.close()
    }

    func child(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }

    static func normalizedPath(_ path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    static func normalizePath(_ path: String) -> String {
        normalizedPath(path)
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        normalizedPath(a) == normalizedPath(b)
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        let inner = normalizedPath(path), outer = normalizedPath(folder)
        return inner != outer && (outer == "/" || inner.hasPrefix(outer + "/"))
    }

    func entries(_ path: String) async throws -> [Entry] {
        try await withClient { client in
            let rows = try await client.listDirectory(atPath: path)
            return rows.flatMap(\.components).compactMap { item -> Entry? in
                guard (try? safeName(item.filename)) != nil else { return nil }
                let kind = (item.attributes.permissions ?? 0) & 0o170000
                let isFolder = kind == 0o040000
                guard isFolder || kind == 0 || kind == 0o100000 else { return nil }
                let bytes = isFolder ? nil : item.attributes.size.map { Int64(min($0, UInt64(Int64.max))) }
                let modified = item.attributes.accessModificationTime?.modificationTime
                return Entry(id: item.filename, name: item.filename, isFolder: isFolder, bytes: bytes, date: modified,
                             look: Self.look(of: item.attributes))
            }
        }
    }

    func createDirectory(atPath path: String) async throws {
        try await withClient { try await $0.createDirectory(atPath: path) }
    }

    func rename(at oldPath: String, to newPath: String) async throws {
        try await withClient { try await $0.rename(at: oldPath, to: newPath) }
    }

    func removeRecursive(atPath path: String, isFolder: Bool) async throws {
        let clean = Self.normalizedPath(path)
        if isFolder {
            for childEntry in try await entries(clean) {
                try Task.checkCancellation()
                try await removeRecursive(atPath: child(clean, try safeName(childEntry.name)), isFolder: childEntry.isFolder)
            }
            try await withClient { try await $0.rmdir(at: clean) }
        } else {
            try await withClient { try await $0.remove(at: clean) }
        }
    }

    func removeRecursive(_ entry: Entry, in parent: String) async throws {
        let path = child(parent, try safeName(entry.name))
        try await removeRecursive(atPath: path, isFolder: entry.isFolder)
    }

    /// Build 75 NX075-06: one byte range for the media player, without downloading the whole file.
    /// The version is the size and the modified time, so a file replaced during playback is noticed.
    func readRange(atPath remotePath: String, offset: Int64, length: Int) async throws -> RemoteChunk {
        guard offset >= 0, length >= 0 else { throw RemoteMediaError.badRange }
        return try await withClient { client in
            try await client.withFile(filePath: remotePath, flags: .read) { file -> RemoteChunk in
                let attributes = try await file.readAttributes()
                guard let rawSize = attributes.size else { throw RemoteMediaError.notSupported }
                let size = Int64(min(rawSize, UInt64(Int64.max)))
                let stamp = attributes.accessModificationTime?.modificationTime.timeIntervalSince1970 ?? 0
                let end = min(UInt64(offset) + UInt64(length), UInt64(size))
                var cursor = UInt64(offset)
                var data = Data()
                // Servers answer one read with at most a few hundred KiB, so a range takes several reads.
                while cursor < end {
                    try Task.checkCancellation()
                    let want = UInt32(min(end - cursor, 262_144))
                    let buffer = try await file.read(from: cursor, length: want)
                    guard buffer.readableBytes > 0 else { break }
                    data.append(contentsOf: buffer.readableBytesView)
                    cursor += UInt64(buffer.readableBytes)
                }
                return RemoteChunk(data: data, size: size, revision: "sftp:\(size):\(stamp)")
            }
        }
    }

    func downloadFile(atPath remotePath: String, to output: URL, meter: TransferMeter = TransferMeter()) async throws {
        try meter.check()
        try await withClient { client in
            try Data().write(to: output, options: .withoutOverwriting)
            do {
                try await client.withFile(filePath: remotePath, flags: .read) { file in
                    let writer = try FileHandle(forWritingTo: output)
                    defer { try? writer.close() }
                    try meter.check()
                    try await SFTPPipeline.download(file, into: writer) { count in
                        meter.add(Int64(count))
                        try meter.check()
                    }
                    try writer.synchronize()
                }
            } catch {
                try? Files.fm.removeItem(at: output)
                throw error
            }
        }
    }

    /// `asked`: what the question about Replace was about. `inNewFolder`: the copy has just made the folder itself.
    /// `tell` takes the names that are left at the end. Without it the app's own notice says them.
    func uploadFile(at localURL: URL, toPath remotePath: String, replacing: Bool, meter: TransferMeter = TransferMeter(),
                    asked: ServerLook? = nil, inNewFolder: Bool = false, tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        let clean = Self.normalizedPath(remotePath)
        let directory = (clean as NSString).deletingLastPathComponent
        let name = (clean as NSString).lastPathComponent
        try await uploadSingleFile(localURL, toDirectory: directory.isEmpty ? "/" : directory, as: name, replacing: replacing,
                                   meter: meter, asked: asked, inNewFolder: inNewFolder, tell: tell)
    }

    func download(_ entry: Entry, from parent: String, to output: URL, meter: TransferMeter) async throws {
        try meter.check()
        let remotePath = child(parent, try safeName(entry.name))
        if entry.isFolder {
            try Files.fm.createDirectory(at: output, withIntermediateDirectories: false)
            for childEntry in try await entries(remotePath) {
                try await download(childEntry, from: remotePath, to: output.appendingPathComponent(childEntry.name), meter: meter)
            }
            return
        }
        try await downloadFile(atPath: remotePath, to: output, meter: meter)
    }

    // Uploads a local file or directory to SFTP. Files stage to a hidden `.NX-` temp name and swap atomically
    // so the destination file is preserved untouched if the transfer fails or is cancelled.
    func upload(_ localURL: URL, toDirectory directory: String, as name: String, replacing: Bool, meter: TransferMeter) async throws {
        try meter.check()
        let info = try localURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
        if info.isSymbolicLink == true {
            throw ExplorerError("Uploading symbolic links is unsupported.", why: .unsupported)
        }
        let target = child(directory, try safeName(name))
        if info.isDirectory == true {
            if !replacing {
                try await createDirectory(atPath: target)
            } else {
                try? await createDirectory(atPath: target)
            }
            let children = try Files.fm.contentsOfDirectory(at: localURL, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            for childURL in children where !HiddenNames.isLeftOut(childURL.lastPathComponent) {
                let cInfo = try? childURL.resourceValues(forKeys: [.isSymbolicLinkKey])
                if cInfo?.isSymbolicLink == true { continue }
                try await upload(childURL, toDirectory: target, as: childURL.lastPathComponent, replacing: replacing, meter: meter)
            }
            return
        }
        try await uploadSingleFile(localURL, toDirectory: directory, as: name, replacing: replacing, meter: meter)
    }

    /// Build 84: the file arrives under a hidden name, and the five steps of `ServerReplace` give it its own.
    func uploadSingleFile(_ localURL: URL, toDirectory directory: String, as name: String, replacing: Bool, meter: TransferMeter,
                          asked: ServerLook? = nil, inNewFolder: Bool = false, tell: ((ReplaceEnd) -> Void)? = nil) async throws {
        let name = try safeName(name)
        let folder = SFTPOperationDirectory(session: self, path: directory)
        // Without a question of its own the look right before the upload is the question.
        let approved = replacing ? try await folder.whatIsThere(name, asked: asked) : nil
        try await OperationRecovery.shared.arrive(name, replacing: approved, in: folder, inNewFolder: inNewFolder, tell: tell) { hidden, sent in
            try await self.send(localURL, to: self.child(directory, hidden), sent: sent, meter: meter)
        }
    }

    /// Writes a file under a name that belongs to this copy alone, so after a new connection it may begin again.
    private func send(_ localURL: URL, to path: String, sent: SentBytes, meter: TransferMeter) async throws {
        let size = Int64(try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        // The first time nothing may have this name. The second time its own first part lies there.
        var once = SFTPOpenFileFlags.forceCreate
        var counted: Int64 = 0
        sent.set(0, all: size == 0)
        try await withClient { client in
            let flags: SFTPOpenFileFlags = [.write, .create, once]
            once = .truncate
            let remote = try await client.openFile(filePath: path, flags: flags)
            sent.set(0, all: size == 0)
            meter.add(-counted, transferred: false)
            counted = 0
            do {
                let reader = try FileHandle(forReadingFrom: localURL)
                defer { try? reader.close() }
                do {
                    try await SFTPPipeline.upload(from: reader, to: remote, before: { try meter.check() }) { count in
                        meter.add(Int64(count))
                        counted += Int64(count)
                    }
                } catch {
                    // What was read may have gone out, no more than that.
                    let read = Int64((try? reader.offset()) ?? UInt64(size))
                    sent.set(read, all: read >= size, refused: Self.isAnswer(error))
                    throw error
                }
                sent.set(size, all: true)
                try await remote.close()
            } catch {
                try? await remote.close()
                throw error
            }
        }
    }
}

/// One try to connect to an SFTP server, with everything it needs.
struct SFTPAttempt: Sendable {
    let host: String
    let port: Int
    let user: String
    let auth: SFTPAuth
    var pinnedKey: String?
    /// "Remember this server" of the form.
    var remembering = false
    /// The saved server that was tapped. It is on the list already.
    var savedServer: SavedSFTPServer?
}

/// Build 81: connects for the page "SFTP server". A question about a server's key belongs to the try that was refused, so
/// "Trust" repeats exactly this try with the new key, whatever the form holds by then.
@MainActor
final class SFTPConnector: ObservableObject {
    struct Question {
        let key: SFTPHostKeyChallenge
        let attempt: SFTPAttempt
    }
    @Published private(set) var busy = false
    @Published var error: String?
    @Published var question: Question?
    let saved: SavedSFTPServers
    private var task: Task<Void, Never>?

    init(saved: SavedSFTPServers = .shared) { self.saved = saved }

    /// A tap on a saved server connects with its own values. False when its password or key isn't on this iPhone any more.
    func open(_ server: SavedSFTPServer, connected: @escaping @MainActor (SFTPSession) -> Void) -> Bool {
        guard let auth = saved.auth(for: server) else { return false }
        connect(SFTPAttempt(host: server.host, port: server.port, user: server.user, auth: auth,
                            pinnedKey: server.hostPublicKey, savedServer: server), connected: connected)
        return true
    }

    /// "Trust & Connect" and "Replace & Trust Key".
    func trust(_ question: Question, connected: @escaping @MainActor (SFTPSession) -> Void) {
        self.question = nil
        var attempt = question.attempt
        attempt.pinnedKey = question.key.openSSHPublicKey
        connect(attempt, connected: connected)
    }

    func cancel() { task?.cancel() }

    func connect(_ attempt: SFTPAttempt, connected: @escaping @MainActor (SFTPSession) -> Void) {
        busy = true
        error = nil
        task = NXDiagnostics.asOne { Task {
            defer { busy = false }
            do {
                let session = try await SFTPSession.connect(host: attempt.host, port: attempt.port, user: attempt.user,
                                                            auth: attempt.auth, pinnedHostKey: attempt.pinnedKey)
                guard !Task.isCancelled else {
                    await session.disconnect()
                    return
                }
                if let key = attempt.pinnedKey, !key.isEmpty {
                    if let server = attempt.savedServer {
                        if key != server.hostPublicKey { saved.setHostKey(key, of: server) }
                    } else if attempt.remembering {
                        let record = SavedSFTPServer(
                            host: attempt.host, port: attempt.port, user: attempt.user, authKind: attempt.auth.kind,
                            hostPublicKey: key, fingerprint: SFTPKeyTools.fingerprint(for: key)
                        )
                        saved.remember(record, secret: attempt.auth.secret, passphrase: attempt.auth.passphrase)
                    }
                }
                connected(session)
            } catch let key as SFTPHostKeyChallenge {
                if key.isMismatch { NXProblem.note(key, doing: .connect, at: NXPlace(.sftp)) }
                question = Question(key: key, attempt: attempt)
            } catch {
                if !Task.isCancelled { self.error = NXProblem.text(error, doing: .connect, at: NXPlace(.sftp)) }
            }
        } }
    }
}

struct SFTPConnectionSheet: View {
    /// A fingerprint is there to be compared: in portrait one line cut its end off.
    private static let fingerprintLines: Int = {
        if #available(iOS 27, *) { return 2 }
        return 1
    }()
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var saved: SavedSFTPServers
    @StateObject private var connector: SFTPConnector
    @State private var host: String
    @State private var port: String
    @State private var user: String
    @State private var authKind: SFTPAuthKind
    @State private var password = ""
    @State private var privateKey = ""
    @State private var passphrase = ""
    @State private var hostPublicKey: String
    @State private var remember = true
    @State private var pickingKeyFile = false
    let connected: (SFTPSession) -> Void
    private var busy: Bool { connector.busy }

    init(prefill: SavedSFTPServer? = nil, connector: SFTPConnector? = nil, connected: @escaping (SFTPSession) -> Void) {
        let connector = connector ?? SFTPConnector()
        _connector = StateObject(wrappedValue: connector)
        _saved = ObservedObject(wrappedValue: connector.saved)
        _host = State(initialValue: prefill?.host ?? "")
        _port = State(initialValue: String(prefill?.port ?? 22))
        _user = State(initialValue: prefill?.user ?? "")
        _authKind = State(initialValue: prefill?.authKind ?? .password)
        _hostPublicKey = State(initialValue: prefill?.hostPublicKey ?? "")
        self.connected = connected
    }

    var body: some View {
        NavigationStack {
            Form {
                if !saved.all.isEmpty {
                    Section {
                        ForEach(saved.all) { item in
                            Button { openSaved(item) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Label(item.title, systemImage: "terminal")
                                    Text("\(item.authKind.title) · \(item.fingerprint)")
                                        .font(.caption2)
                                        .foregroundStyle(Seaglass.grey)
                                        .lineLimit(Self.fingerprintLines)
                                }
                            }
                            .disabled(busy)
                        }
                        .onDelete { offsets in
                            for item in offsets.map({ saved.all[$0] }) { saved.forget(item) }
                        }
                    } header: { Text("Saved SFTP servers") } footer: {
                        Text("Swipe left to forget a server and its saved credentials.")
                    }
                }

                Section("Server") {
                    TextField("Hostname or IP address", text: $host)
                    TextField("Port", text: $port).keyboardType(.numberPad)
                    TextField("Username", text: $user).textContentType(.username)
                }

                Section {
                    Picker("Authentication", selection: $authKind) {
                        ForEach(SFTPAuthKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    if authKind == .password {
                        SecureField("Password", text: $password).textContentType(.password)
                    } else {
                        TextField("Paste OpenSSH private key (Ed25519 / RSA / ECDSA)", text: $privateKey, axis: .vertical)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(3...6)
                        Button("Import key file…", systemImage: "key") { pickingKeyFile = true }
                        SecureField("Key passphrase (optional)", text: $passphrase)
                    }
                    Toggle("Remember this server", isOn: $remember)
                } header: { Text("Credentials") } footer: {
                    Text("Saved passwords and SSH private keys are stored in this iPhone’s Keychain.")
                }

                Section {
                    TextField("OpenSSH host public key (optional)", text: $hostPublicKey, axis: .vertical)
                        .font(.system(.caption, design: .monospaced))
                } header: { Text("Host identity") } footer: {
                    Text("Leave blank to verify the server’s SHA-256 fingerprint on first connection before credentials are sent.")
                }

                if let error = connector.error { Text(error).foregroundStyle(Seaglass.red).font(.callout) }

                Button {
                    startConnect()
                } label: {
                    if busy { ProgressView() } else { Text("Connect") }
                }
                .disabled(busy || host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("SFTP server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { connector.cancel(); dismiss() }
                }
            }
            .fileImporter(isPresented: $pickingKeyFile, allowedContentTypes: [.item]) { result in
                if let url = try? result.get() {
                    let grant = FolderGrant(url)
                    defer { withExtendedLifetime(grant) {} }
                    if let content = try? String(contentsOf: url, encoding: .utf8) {
                        privateKey = content
                    }
                }
            }
            .accentOnEveryPage()
            .alert(
                connector.question?.key.isMismatch == true ? "Host Key Changed!" : "Verify Server Fingerprint",
                isPresented: Binding(get: { connector.question != nil }, set: { if !$0 { connector.question = nil } }),
                presenting: connector.question
            ) { question in
                if question.key.isMismatch {
                    Button("Cancel", role: .cancel) { connector.question = nil }
                    Button("Replace & Trust Key", role: .destructive) { trust(question) }
                } else {
                    Button("Trust & Connect") { trust(question) }
                    Button("Cancel", role: .cancel) { connector.question = nil }
                }
            } message: { question in
                let info = question.key
                if info.isMismatch {
                    Text("WARNING: The host key for \(info.host):\(String(info.port)) does not match the saved key. No credentials were sent.\n\n\(info.algorithm)\n\(info.fingerprint)")
                } else {
                    Text("No credentials have been sent yet. Confirm that this fingerprint matches \(info.host):\(String(info.port)):\n\n\(info.algorithm)\n\(info.fingerprint)")
                }
            }
            .questionWords()
            .onDisappear { connector.cancel() }
        }
    }

    private func opened(_ session: SFTPSession) {
        connected(session)
        dismiss()
    }

    private func openSaved(_ item: SavedSFTPServer) {
        guard !connector.open(item, connected: opened) else { return }
        host = item.host
        port = String(item.port)
        user = item.user
        authKind = item.authKind
        // The password or key of the server before must not go to this one.
        password = ""
        privateKey = ""
        passphrase = ""
        hostPublicKey = item.hostPublicKey
        connector.error = "Enter the credentials for \(item.title)."
    }

    private func trust(_ question: SFTPConnector.Question) {
        let attempt = question.attempt
        // The key goes into the form only if the form is where this server was typed, and still holds it.
        if attempt.savedServer == nil, host.trimmingCharacters(in: .whitespacesAndNewlines) == attempt.host,
           port.trimmingCharacters(in: .whitespacesAndNewlines) == String(attempt.port) {
            hostPublicKey = question.key.openSSHPublicKey
        }
        connector.trust(question, connected: opened)
    }

    private func startConnect() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let portNum = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(portNum) else {
            connector.error = "Enter a port from 1 to 65535."
            return
        }
        let auth: SFTPAuth = authKind == .password
            ? .password(password)
            : .privateKey(pem: privateKey, passphrase: passphrase.isEmpty ? nil : passphrase)
        let typedKey = hostPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        connector.connect(SFTPAttempt(host: trimmedHost, port: portNum, user: trimmedUser, auth: auth,
                                      pinnedKey: typedKey.isEmpty ? nil : hostPublicKey, remembering: remember), connected: opened)
    }
}

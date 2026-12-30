import Foundation

/// Build 85: one door for every error that reaches the screen. The words on the screen stay as they are; beside them goes one line
/// into the log: what was being done, on what kind of place, the kind of error and its number, and the lines of the code that made
/// the error and showed it. Never a name, a path, an address or the text of the error.
///
/// `Scripts/check_problem.py` belongs to the checks: no place may show an error without this, and no kind of error of this app may be
/// without its word.

// MARK: - Words

/// What was being done. The Companion's `wrong.rs` has a sentence for each; one of its tests compares the two lists.
enum NXDoing: String, CaseIterable {
    case openFolder = "open_folder", refresh, restore, openFile = "open_file"
    case rename, batchRename = "batch_rename", delete, newFolder = "new_folder", newFile = "new_file", save, saveCopy = "save_copy"
    case copy, move, paste, cut, zip, unpack, share, info, checksum, search, duplicates, compare
    case connect, switchWay = "switch_way", disconnect, pair, trust, addFolder = "add_folder", listShares = "list_shares"
    case photos, viewer, scad, gcode, thumbnail, settings, cleanUp = "clean_up"
    case sendReport = "send_report", exportLog = "export_log", updatePC = "update_pc"
    case serve, cable, wifiLink = "wifi_link", device, clipboard
    // Only steps, never an error of their own.
    case tab, view, select, sheet, front, behind
}

/// Why, when the app knows it. One fixed word; the Companion makes the sentence.
enum NXWhy: String, CaseIterable {
    case nameTaken = "name_taken", notFound = "not_found", refused, inUse = "in_use", name, link
    case phoneFull = "phone_full", pcFull = "pc_full", serverFull = "server_full"
    case changed, sourceChanged = "source_changed", otherFolder = "other_folder", notTrusted = "not_trusted"
    case checksumMismatch = "checksum_mismatch", unverified, connectionLost = "connection_lost", noAnswer = "no_answer"
    case cantConnect = "cant_connect", offline, cableOut = "cable_out", certificate, otherKey = "other_key"
    case wrongPassword = "wrong_password", damaged, noPhotoAccess = "no_photo_access", noAccess = "no_access"
    case unsupported, readOnly = "read_only", tooLarge = "too_large", stopped, backgroundStopped = "background_stopped"
}

extension NXWhy {
    /// The number that the SMB library gives. A server that doesn't let anyone in gives the same one for a wrong password.
    init?(serverErrno code: Int32, connecting: Bool) {
        switch code {
        case EACCES, EPERM: self = connecting ? .wrongPassword : .refused
        case ENOENT, ENOTDIR: self = .notFound
        case EEXIST: self = .nameTaken
        case ENOSPC, EDQUOT: self = .serverFull
        case EROFS: self = .readOnly
        case EBUSY: self = .inUse
        case ETIMEDOUT: self = .noAnswer
        case ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN: self = .cantConnect
        case ECONNRESET, ECONNABORTED, ENOTCONN, EPIPE: self = .connectionLost
        default: return nil
        }
    }
}

/// The kind of place, and the way to it.
struct NXPlace: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable { case iphone, icloud, pc, smb, sftp, webdav, server, photos, archive, mixed }
    var kind: Kind
    var way: Way?
    enum Way: String, CaseIterable, Sendable { case usb, wifi, away }

    init(_ kind: Kind, way: Way? = nil) {
        self.kind = kind
        self.way = way
    }

    static let iphone = NXPlace(.iphone)
    static let icloud = NXPlace(.icloud)
    static let photos = NXPlace(.photos)
    static let archive = NXPlace(.archive)
    static func pc(_ link: CompanionLink?) -> NXPlace { NXPlace(.pc, way: link.flatMap { Way(rawValue: $0.rawValue) }) }

    static func of(_ location: Location) -> NXPlace {
        switch location {
        case let .folder(grant, url):
            return grant.place == .iCloudDrive || url.path.contains("/" + Place.iCloudDrive.rootName) ? .icloud : .iphone
        case let .place(place): return place == .iCloudDrive ? .icloud : .iphone
        case .selectedFiles: return .iphone
        case .share: return NXPlace(.smb)
        case .sftp: return NXPlace(.sftp)
        case let .webdav(session, _): return session.capabilities.isCompanion ? .pc(session.activeLink) : NXPlace(.webdav)
        case .photos: return .photos
        case .archive: return .archive
        }
    }

    /// Of a copy: the side that isn't this iPhone, or both.
    static func of(_ origin: Location, _ destination: Location) -> NXPlace {
        let ends = [of(origin.base), of(destination.base)]
        let away = ends.filter { ![.iphone, .icloud, .photos].contains($0.kind) }
        if away.count == 2, away[0].kind != away[1].kind { return NXPlace(.mixed, way: away[0].way ?? away[1].way) }
        return away.first ?? ends[1]
    }
}

extension FileAction {
    var doing: NXDoing {
        switch self {
        case .createFolder: return .newFolder
        case .createFile: return .newFile
        case .rename: return .rename
        case .delete: return .delete
        }
    }
    /// How many items it is about.
    var count: Int {
        if case let .delete(entries) = self { return entries.count }
        return 1
    }
}

extension NXDiagnostics {
    /// What `work` starts gets an id of its own: the PC writes the same id beside its lines, so the report finds both sides of one tap.
    @discardableResult
    static func asOne<T>(_ work: () -> T) -> T { $operation.withValue(newID()) { work() } }
}

// MARK: - Kinds of errors

/// The line of this app's code that made an error.
struct NXCodePlace: Equatable, Sendable {
    let file: String
    let line: UInt

    init(_ file: StaticString, _ line: UInt) {
        self.file = Self.name("\(file)")
        self.line = line
    }

    /// `Browser` of `Newexplorer/Browser.swift`.
    static func name(_ file: String) -> String {
        let last = file.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        return NXProblem.word(last.hasSuffix(".swift") ? String(last.dropLast(6)) : last)
    }
}

/// Every kind of error that this app makes itself says a fixed word, and what else it knows.
protocol NXOwnError: Error {
    var nxWord: String { get }
    var nxWhy: NXWhy? { get }
    /// The status of a server's answer.
    var nxStatus: Int? { get }
    /// Only errors that are made in many places need it. For the others the word says enough.
    var nxPlace: NXCodePlace? { get }
    /// A question that comes again, such as for the password of an archive. It is a hint and no problem.
    var nxIsQuestion: Bool { get }
}

extension NXOwnError {
    var nxWhy: NXWhy? { nil }
    var nxStatus: Int? { nil }
    var nxPlace: NXCodePlace? { nil }
    var nxIsQuestion: Bool { false }
}

extension ExplorerError: NXOwnError {
    var nxWord: String { "explorer" }
    var nxWhy: NXWhy? { why }
    var nxStatus: Int? { status }
    var nxPlace: NXCodePlace? { NXCodePlace(file, line) }
}
extension RemoteFileChanged: NXOwnError {
    var nxWord: String { "file_changed" }
    var nxWhy: NXWhy? {
        switch reason {
        case .changed: return .changed
        case .deleted: return .notFound
        case .unknown: return .noAnswer
        case .needsUpdate: return .unsupported
        }
    }
}
extension RemoteMediaError: NXOwnError {
    var nxWord: String { "media" }
    var nxWhy: NXWhy? { self == .revisionChanged ? .changed : self == .notSupported ? .unsupported : nil }
}
extension SFTPHostKeyChallenge: NXOwnError {
    var nxWord: String { "ssh_key" }
    var nxWhy: NXWhy? { isMismatch ? .otherKey : nil }
}
extension SMBUploadRefused: NXOwnError {
    var nxWord: String { "smb_upload" }
    var nxWhy: NXWhy? { .refused }
}
extension ScanControl.Interrupted: NXOwnError {
    var nxWord: String { "scan" }
    var nxWhy: NXWhy? { .backgroundStopped }
}
extension NoClearAnswer: NXOwnError {
    var nxWord: String { "no_clear_answer" }
    var nxWhy: NXWhy? { .noAnswer }
}
extension ReplaceStopped: NXOwnError {
    var nxWord: String { "replace_stopped" }
    var nxWhy: NXWhy? { .changed }
}
extension TransferStopped: NXOwnError {
    var nxWord: String { "transfer_stopped" }
    var nxWhy: NXWhy? { .stopped }
}
extension TransferUncertain: NXOwnError {
    var nxWord: String { "uncertain" }
    var nxWhy: NXWhy? { .noAnswer }
}
extension USBResumableUploads.Refusal: NXOwnError {
    var nxWord: String { "upload_refusal" }
}
extension WebDAVCertificateChallenge: NXOwnError {
    var nxWord: String { "certificate" }
    var nxWhy: NXWhy? { isMismatch ? .certificate : nil }
}
extension ReplaceRefused: NXOwnError {
    var nxWord: String { "replace_refused" }
    var nxWhy: NXWhy? { .changed }
}
extension NameTakenOnServer: NXOwnError {
    var nxWord: String { "name_taken" }
    var nxWhy: NXWhy? { .nameTaken }
}
extension ServerCopyUnavailable: NXOwnError {
    var nxWord: String { "server_copy" }
    var nxWhy: NXWhy? { .unsupported }
}
extension DownloadChecksumMismatch: NXOwnError {
    var nxWord: String { "checksum" }
    var nxWhy: NXWhy? { .checksumMismatch }
}

// MARK: - The door

enum NXProblem {
    /// The words for the screen, the same as ever, and one line in the log. What a person stopped is no error, and a password that is
    /// asked for again is none either.
    /// `shown`: the error whose words the person reads, where the app explains the first one in words of its own.
    static func text(_ error: Error, as shown: Error? = nil, doing: NXDoing, at place: NXPlace? = nil, began: TimeInterval? = nil,
                     id: String = NXDiagnostics.operation, log: NXDiagnostics = .shared,
                     file: StaticString = #fileID, line: UInt = #line) -> String {
        note(error, doing: doing, at: place, why: (shown as? NXOwnError)?.nxWhy, began: began, id: id, log: log, file: file, line: line)
        return (shown ?? error).localizedDescription
    }

    /// The words of an answer to the PC, when this iPhone couldn't do what the PC asked for. That something isn't there any more is no
    /// error of this iPhone; the PC's own line says it.
    static func served(_ error: Error, log: NXDiagnostics = .shared, file: StaticString = #fileID, line: UInt = #line) -> String {
        isMissing(error) ? error.localizedDescription : text(error, doing: .serve, at: .iphone, log: log, file: file, line: line)
    }

    static func isMissing(_ error: Error) -> Bool {
        let system = error as NSError
        switch system.domain {
        case NSCocoaErrorDomain: return system.code == CocoaError.fileNoSuchFile.rawValue || system.code == CocoaError.fileReadNoSuchFile.rawValue
        case NSPOSIXErrorDomain: return system.code == Int(ENOENT)
        default: return false
        }
    }

    /// Only the line, for a place that shows words of its own.
    static func note(_ error: Error, doing: NXDoing, at place: NXPlace? = nil, why: NXWhy? = nil, began: TimeInterval? = nil,
                     id: String = NXDiagnostics.operation, log: NXDiagnostics = .shared,
                     file: StaticString = #fileID, line: UInt = #line) {
        guard !isStop(error) else { return }
        var fields = facts(error)
        fields["doing"] = doing.rawValue
        if fields["reason"] == nil, let why { fields["reason"] = why.rawValue }
        if let place {
            fields["place"] = place.kind.rawValue
            if let way = place.way { fields["transport"] = way.rawValue }
        }
        let shown = NXCodePlace(file, line)
        fields["msg_file"] = shown.file
        fields["msg_line"] = shown.line
        if let began { fields["elapsed_ms"] = Int64(max(ProcessInfo.processInfo.systemUptime - began, 0) * 1000) }
        log.problem((error as? NXOwnError)?.nxIsQuestion == true ? "hint" : "problem", fields: fields, id: id)
    }

    /// Words that only tell what to do next, such as "Some selected items can only be copied". No problem, but a line.
    static func hint(_ words: String, doing: NXDoing, at place: NXPlace? = nil, why: NXWhy? = nil, log: NXDiagnostics = .shared,
                     file: StaticString = #fileID, line: UInt = #line) -> String {
        let shown = NXCodePlace(file, line)
        var fields: [String: Any] = ["doing": doing.rawValue, "msg_file": shown.file, "msg_line": shown.line]
        if let place { fields["place"] = place.kind.rawValue }
        if let why { fields["reason"] = why.rawValue }
        log.problem("hint", fields: fields, id: NXDiagnostics.operation)
        return words
    }

    static func isStop(_ error: Error) -> Bool {
        if error is CancellationError || error is TransferStopped { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        if let cocoa = error as? CocoaError, cocoa.code == .userCancelled { return true }
        return false
    }

    /// The kind of an error and its number, never its text.
    static func facts(_ error: Error) -> [String: Any] {
        var fields: [String: Any] = [:]
        if let own = error as? NXOwnError {
            fields["error"] = word(own.nxWord)
            if let why = own.nxWhy { fields["reason"] = why.rawValue }
            if let status = own.nxStatus { fields["status"] = status }
            if let place = own.nxPlace {
                fields["src_file"] = place.file
                fields["src_line"] = place.line
            }
            return fields
        }
        let system = error as NSError
        fields["code"] = system.code
        switch system.domain {
        case NSURLErrorDomain: fields["error"] = "url"
        case NSCocoaErrorDomain: fields["error"] = "cocoa"
        case NSPOSIXErrorDomain: fields["error"] = "posix"
        case "PHPhotosErrorDomain": fields["error"] = "photos"
        default: fields["error"] = kind(type(of: error) is NSError.Type ? system.domain : String(describing: type(of: error)))
        }
        if let below = system.userInfo[NSUnderlyingErrorKey] as? NSError, below.domain == NSPOSIXErrorDomain, system.domain != NSPOSIXErrorDomain {
            fields["os"] = below.code
        }
        return fields
    }

    /// The name of the kind in its library's code, such as `NIOSSHError` or `com.apple.photos.error`. Anything with a space or another
    /// character is no such name.
    private static func kind(_ name: String) -> String {
        let fits = name.first?.isASCII == true && name.first?.isLetter == true
            && name.utf8.allSatisfy { (97...122).contains($0) || (65...90).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 95 }
        return fits ? word(name) : "other"
    }

    /// Letters, digits and _, at most 32 of them, as the Companion's report takes them.
    static func word(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(32).map { scalar -> Unicode.Scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", "_": return scalar
            default: return "_"
            }
        }))
    }
}

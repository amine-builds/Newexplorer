import XCTest
#if os(iOS)
import Photos
#endif
@testable import Newexplorer

/// Build 85: 20 errors on purpose. `errors85.json` holds the rows that both apps write for them. Here the app makes its rows again, with
/// its own errors wherever that goes without a PC, and they have to be the same. The Companion's tests (`wrong.rs`) do that for the PC's
/// rows, and then make the report out of the list: it has to name each error with its place.
final class ErrorsOnPurposeTests: XCTestCase {
    /// Only the numbers of lines and the times differ from run to run, and here the test is what shows the error.
    static let changing: Set<String> = ["schema", "component", "build", "utc_ms", "uptime_ms", "pid", "seq", "dropped", "operation", "ms",
                                        "src_line", "msg_line", "msg_file", "elapsed_ms", "app_build"]

    private func list() throws -> [[String: Any]] {
        let beside = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("errors85.json")
        let url = Bundle(for: Self.self).url(forResource: "errors85", withExtension: "json") ?? beside
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
    }

    private func answer(_ status: Int, _ refusal: String? = nil) -> Error {
        let url = URL(string: "http://127.0.0.1:18089/Holiday.jpg")!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: refusal.map { ["X-NX-Refusal": $0] })!
        return WebDAVSession.httpError(for: response, data: Data("Holiday.jpg".utf8))
    }

    /// The error of a copy whose cable has gone, from the part that looks for another way.
    @MainActor
    private func cableOut() async -> Error {
        let id = String(repeating: "AB", count: 32)
        let facts = CompanionRouteFacts(link: .usb, supportsResumableSwitch: true, peerID: id, rootID: id, rootStamp: "RUN-1", basePath: "/",
                                        pinnedCertSHA256: nil, trustedWithToken: false)
        do {
            try await CompanionTransportRouter(grace: 0.05, wait: 0.05, pause: 10_000_000).settle(FakeRoute(facts).target, meter: nil)
            return CancellationError()
        } catch { return error }
    }

    /// What the app does in each case. Missing: 15 and 16, which only the PC writes, and on another system than iOS those that need its
    /// libraries.
    @MainActor
    private func cases(_ folder: URL) async throws -> [Int: (NXDiagnostics) async throws -> Void] {
        let usb = NXPlace.pc(.usb), now = ProcessInfo.processInfo.systemUptime
        let below = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let full = CocoaError(.fileWriteOutOfSpace, userInfo: [NSUnderlyingErrorKey: below, NSFilePathErrorKey: "/Holiday.jpg"])
        let gone = await cableOut()
        let key = SFTPHostKeyChallenge(host: "192.168.1.20", port: 22, openSSHPublicKey: "ssh-ed25519 AAAA", algorithm: "Ed25519",
                                       fingerprint: "SHA256:abc", isMismatch: true)
        let refused = RustSMB2Backend.mapError(code: EACCES, buffer: Array("Holiday: access denied".utf8CString), connecting: true)
        let screen = DispatchQueue(label: "screen")
        var all: [Int: (NXDiagnostics) async throws -> Void] = [
            1: { _ = NXProblem.text(self.answer(409), doing: .rename, at: usb, began: now, log: $0) },
            2: { _ = NXProblem.text(self.answer(409, "in-use"), doing: .delete, at: usb, began: now, log: $0) },
            3: { _ = NXProblem.text(self.answer(404), doing: .openFolder, at: usb, began: now, log: $0) },
            4: { _ = NXProblem.text(URLError(.networkConnectionLost), doing: .openFolder, at: .pc(.wifi), began: now, log: $0) },
            5: { _ = NXProblem.text(gone, doing: .copy, at: usb, began: now, log: $0) },
            6: { _ = NXProblem.text(self.answer(409, "root-changed"), doing: .openFolder, at: usb, began: now, log: $0) },
            7: { _ = NXProblem.text(self.answer(507), doing: .copy, at: usb, began: now, log: $0) },
            8: { _ = NXProblem.text(full, doing: .unpack, at: .iphone, began: now, log: $0) },
            12: { _ = NXProblem.text(refused, doing: .connect, at: NXPlace(.smb), log: $0) },
            13: { NXProblem.note(key, doing: .connect, at: NXPlace(.sftp), log: $0) },
            14: { NXProblem.note(RemoteFileChanged(name: "Holiday.txt", reason: .changed), doing: .save, at: usb, log: $0) },
            17: { log in
                let watch = NXStuckWatch(screen: screen, log: log)
                NXStep.did(.openFolder, at: usb, log: NXDiagnostics(directory: folder.appendingPathComponent("other")))
                watch.start()
                try await Task.sleep(nanoseconds: 300_000_000)
                screen.async { Thread.sleep(forTimeInterval: 0.8) }
                try await Task.sleep(nanoseconds: 1_100_000_000)
                watch.stop()
            },
            18: { log in
                let parts = NXParts()
                parts.add(.icloud, 2.61)
                parts.add(.list, 0.12)
                NXStep.ended(.openFolder, at: .icloud, count: 412, began: 0, now: 3.02, parts: parts, log: log, file: "Newexplorer/Browser.swift")
            },
            19: { log in
                for row in NXCrashNotes.rows(CrashNotesTests.report()).prefix(1) {
                    var row = row
                    // The third place of that report has a name which was made up for the other test.
                    row["frames"] = (row["frames"] as? [String]).map { Array($0.prefix(2)) }
                    log.problem("crash", fields: row, id: "")
                }
            },
        ]
        #if os(iOS)
        all[9] = { _ = NXProblem.text(ArchivePasswordError.wrong, doing: .openFolder, at: .archive, log: $0) }
        all[10] = { log in
            let zip = folder.appendingPathComponent("Holiday.zip")
            try Data(repeating: 7, count: 4_000).write(to: zip)
            do {
                _ = try ArchiveRef(url: zip, parent: .appFiles).items()
                XCTFail("a damaged ZIP opened")
            } catch { _ = NXProblem.text(error, doing: .openFolder, at: .archive, began: now, log: log) }
        }
        all[11] = { log in
            do { try PhotosAccess.check(.denied) } catch { _ = NXProblem.text(error, doing: .openFolder, at: .photos, began: now, log: log) }
        }
        #endif
        return all
    }

    @MainActor
    func testTheAppWritesTheRowsOfTheList() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("purpose-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = try list(), cases = try await cases(folder)
        XCTAssertEqual(list.count, 20)
        for error in list {
            let number = try XCTUnwrap(error["n"] as? Int)
            guard let make = cases[number] else { continue }
            let log = NXDiagnostics(directory: folder.appendingPathComponent("\(number)", isDirectory: true))
            try await make(log)
            let wanted = try XCTUnwrap(error["phone"] as? [[String: Any]]).filter { $0["stage"] as? String != "step" || $0["slow"] != nil }
            let written = try await log.records()
            XCTAssertNil(String(decoding: written, as: UTF8.self).range(of: "Holiday"), "\(number): a name in the log")
            let rows = try written.split(separator: 10).compactMap { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
            XCTAssertEqual(rows.count, wanted.count, "\(number)")
            for (row, want) in zip(rows, wanted) {
                func fixed(_ row: [String: Any]) -> NSDictionary { row.filter { !Self.changing.contains($0.key) } as NSDictionary }
                XCTAssertEqual(fixed(row), fixed(want), "\(number)")
                XCTAssertEqual(row["src_line"] == nil, want["src_line"] == nil, "\(number)")
                XCTAssertEqual(row["msg_line"] == nil, want["msg_line"] == nil, "\(number)")
            }
        }
    }
}

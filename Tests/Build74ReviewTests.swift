import Foundation
import XCTest
@testable import Newexplorer

// Build 74 independent review: fixes for findings 1 to 5 and the diagnostics follow-up.
final class Build74ReviewTests: XCTestCase {

    // MARK: Finding 2 · Replace from the PC over USB or Wi-Fi is recorded

    @MainActor private func startBridge(_ scratch: URL) throws -> (port: Int, pin: String) {
        let bridge = USBBridgeService.shared
        bridge.stop()
        bridge.registerPaneProvider {
            [USBPaneFolderSnapshot(id: "pane_a", title: "Pane A", url: scratch, grant: FolderGrant(scratch))]
        }
        try bridge.start(iphonePort: 0, reversePort: 0)
        return (Int(bridge.iphonePort), bridge.pairingPin)
    }

    @MainActor private func stopBridge() {
        USBBridgeService.shared.stop()
        USBBridgeService.shared.registerPaneProvider { [] }
        OperationRecovery.shared.checkpoint = nil
    }

    /// The PC's own order: ask the iPhone for the file's version, then replace that version only.
    private func put(_ port: Int, _ pin: String, _ path: String, _ body: String) async throws -> Int {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var check = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/_nx_usb/files/check?root=pane_a&path=\(path)")!)
        check.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        let (answer, _) = try await session.data(for: check)
        let facts = try XCTUnwrap(JSONSerialization.jsonObject(with: answer) as? [String: Any])
        let version = try XCTUnwrap(facts["version"] as? String)
        let query = version.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/_nx_usb/files/upload?root=pane_a&path=\(path)&overwrite=1&version=\(query)")!)
        request.httpMethod = "PUT"
        request.setValue(pin, forHTTPHeaderField: "X-NX-Pin")
        request.httpBody = Data(body.utf8)
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    @MainActor func testAReplaceFromThePCLeavesNoHiddenCopyAndNoRecord() async throws {
        let scratch = try Files.workspace()
        defer { try? FileManager.default.removeItem(at: scratch) }
        try Data("old".utf8).write(to: scratch.appendingPathComponent("a.txt"))
        let (port, pin) = try startBridge(scratch)
        defer { stopBridge() }

        let status = try await put(port, pin, "/a.txt", "new version")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(try String(contentsOf: scratch.appendingPathComponent("a.txt"), encoding: .utf8), "new version")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).filter { $0.hasPrefix(".NX-") }, [])
        let scope = OperationScope.local(scratch)
        XCTAssertFalse(OperationRecovery.shared.records().contains { $0.scope == scope })
    }

    /// The app stops after the original moved aside and before the upload took its name. The next launch
    /// puts the original back, and a second pass changes nothing.
    @MainActor func testAReplaceFromThePCStoppedBetweenTheMovesIsUndoneAtTheNextLaunch() async throws {
        let scratch = try Files.workspace()
        defer { try? FileManager.default.removeItem(at: scratch) }
        try Data("old".utf8).write(to: scratch.appendingPathComponent("a.txt"))
        let (port, pin) = try startBridge(scratch)
        defer { stopBridge() }
        OperationRecovery.shared.checkpoint = { if $0 == "replace.before-publish" { throw OperationRecovery.Interrupted() } }

        let status = try await put(port, pin, "/a.txt", "new version")
        XCTAssertNotEqual(status, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("a.txt").path))
        OperationRecovery.shared.checkpoint = nil

        let next = OperationRecovery(directory: OperationRecovery.shared.directory)
        try next.recoverLocal(in: scratch)
        try OperationRecovery(directory: OperationRecovery.shared.directory).recoverLocal(in: scratch)
        XCTAssertEqual(try String(contentsOf: scratch.appendingPathComponent("a.txt"), encoding: .utf8), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).filter { !$0.hasPrefix(".NX-usb-") }, ["a.txt"])
    }
}

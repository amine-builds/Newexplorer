import XCTest
@testable import Newexplorer

final class ShareRecoveryTests: XCTestCase {
    private struct Offline: Error {}

    private actor Directory: RecoveryDirectory {
        var files = ["part.step": "old", ".NX-unrelated": "untouched"]
        var online = true
        func connect(_ online: Bool) { self.online = online }
        func stage(_ name: String) { files[name] = "new" }
        func names() throws -> [String] {
            guard online else { throw Offline() }
            return Array(files.keys)
        }
        func rename(_ from: String, to: String) throws {
            guard online, files[to] == nil, let value = files.removeValue(forKey: from) else { throw Offline() }
            files[to] = value
        }
        func remove(_ name: String) throws {
            guard online, files.removeValue(forKey: name) != nil else { throw Offline() }
        }
    }

    /// What Build 83 has left behind. Its record doesn't say whether the new file is complete, so nothing is deleted.
    func testReconnectBeforeAndAfterLostRenameAcknowledgement() async throws {
        let server = try Share(host: "pc", share: "files", user: "tester", password: "")
        let folder = ShareFolder(server, "/Models")
        for renameApplied in [false, true] {
            let workspace = try Files.workspace()
            defer { try? Files.fm.removeItem(at: workspace) }
            let journal = workspace.appendingPathComponent("FirstLaunch/SMBRecovery")
            try Files.fm.createDirectory(at: journal, withIntermediateDirectories: true)
            let id = UUID(), remote = Directory()
            // The words of Build 83, as they stand on the iPhone.
            let old = """
            {"id":"\(id.uuidString)","folder":{"host":"pc","share":"files","user":"tester","path":"\(Share.pathKey("/Models"))"},
             "name":"part.step","upload":true,"replacing":true,"published":false}
            """
            try Data(old.utf8).write(to: journal.appendingPathComponent(id.uuidString + ".json"))
            await remote.stage(".NX-" + id.uuidString)
            try await remote.rename("part.step", to: ".NX-old-" + id.uuidString)
            if renameApplied { try await remote.rename(".NX-" + id.uuidString, to: "part.step") }
            await remote.connect(false)
            let relaunched = ShareRecovery(directory: journal)
            do {
                try await relaunched.recover(in: folder, remote: remote)
                XCTFail("Without a connection nobody knows what is there")
            } catch { XCTAssertTrue(error is Offline) }
            XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: journal.path).count, 1)
            await remote.connect(true)
            try await relaunched.recover(in: folder, remote: remote)
            try await relaunched.recover(in: folder, remote: remote)
            let files = await remote.files
            XCTAssertEqual(files["part.step"], renameApplied ? "new" : "old")
            XCTAssertEqual(files[".NX-unrelated"], "untouched")
            XCTAssertEqual(files.count, 3)
            XCTAssertEqual(files.first { $0.key.hasPrefix("Recovered-") }?.value, renameApplied ? "old" : "new")
            XCTAssertEqual(try Files.fm.contentsOfDirectory(atPath: journal.path), [])
        }
    }

    /// The speed test's own file is the only thing that is deleted here.
    func testOnlyTheSpeedTestsOwnFileIsDeleted() async throws {
        let server = try Share(host: "pc", share: "files", user: "tester", password: "")
        let folder = ShareFolder(server, "/Models"), workspace = try Files.workspace()
        defer { try? Files.fm.removeItem(at: workspace) }
        let recovery = ShareRecovery(directory: workspace.appendingPathComponent("SMBRecovery")), remote = Directory()
        do {
            try await recovery.withBenchmarkStage(in: folder, remote: remote) { stage in
                await remote.stage(stage)
                throw Offline()
            }
        } catch { XCTAssertTrue(error is Offline) }
        let files = await remote.files
        XCTAssertEqual(files, ["part.step": "old", ".NX-unrelated": "untouched"])
    }
}

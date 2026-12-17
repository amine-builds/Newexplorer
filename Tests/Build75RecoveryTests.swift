import CryptoKit
import Foundation
import XCTest
@testable import Newexplorer

// Build 75 (NX075-01): regression tests for the Build 74 review findings on the iPhone side.
final class Build75RecoveryTests: XCTestCase {

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("b75-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Build 74's fingerprint, kept here so records written by Build 74 are proven to still match.
    private func build74Fingerprint(_ folder: URL) throws -> String {
        var lines: [String] = []
        func walk(_ url: URL, _ relative: String) throws {
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                let child = url.appendingPathComponent(name)
                let path = relative.isEmpty ? name : relative + "/" + name
                var info = stat()
                XCTAssertEqual(lstat(child.path, &info), 0)
                let kind = info.st_mode & S_IFMT
                lines.append("\(path)|\(kind)|\(info.st_ino)|\(info.st_size)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)")
                if kind == S_IFDIR { try walk(child, path) }
            }
        }
        try walk(folder, "")
        return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func testStreamingFingerprintMatchesBuild74() throws {
        let root = try scratch()
        let inner = root.appendingPathComponent("A/B", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: root.appendingPathComponent("A/one.txt"))
        try Data("two".utf8).write(to: inner.appendingPathComponent("two.txt"))
        XCTAssertEqual(try ItemIdentity.contentsFingerprint(root), try build74Fingerprint(root))
        let empty = try scratch()
        XCTAssertEqual(try ItemIdentity.contentsFingerprint(empty), try build74Fingerprint(empty))
    }

    func testNamedListingFingerprintsOnlyTheNamedFolders() async throws {
        let root = try scratch()
        for name in ["Wanted", "Other"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent("f.txt"))
        }
        let items = try await LocalOperationDirectory(url: root).items(naming: ["wanted"])
        XCTAssertNotNil(items.first { $0.name == "Wanted" }?.identity.contents)
        XCTAssertNil(items.first { $0.name == "Other" }?.identity.contents)
    }

    func testDetachedWorkKeepsTheOperationID() async throws {
        let id = "abcdef1234567890abcdef1234567890"
        let seen = try await NXDiagnostics.$operation.withValue(id) {
            try await NXDiagnostics.detached { NXDiagnostics.operation }.value
        }
        XCTAssertEqual(seen, id)
        let plain = await Task.detached { NXDiagnostics.operation }.value
        XCTAssertEqual(plain, "")
    }

    func testCaseOnlyRenameGoesThroughRecordedRename() throws {
        let root = try scratch()
        let old = root.appendingPathComponent("photo.JPG")
        try Data("x".utf8).write(to: old)
        try FileActions.renameLocal(from: old, to: root.appendingPathComponent("photo.jpg"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["photo.jpg"])
    }
}

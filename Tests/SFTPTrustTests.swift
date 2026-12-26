import CryptoKit
import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

/// Build 81: "Trust & Connect" and "Replace & Trust Key" go on with the try that the question belongs to, not with what stands
/// in the form. The server is Scripts/sftp_test_server.py on GitHub's Mac.
@MainActor
final class SFTPTrustTests: XCTestCase {
    /// The simulator's test host has no Keychain, so the secrets are kept here. Counts every change.
    private final class Secrets: SecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String: String] = [:]
        private var count = 0
        var all: [String: String] { lock.withLock { kept } }
        var changes: Int { lock.withLock { count } }
        func set(_ secret: String, account: String) -> Bool {
            lock.withLock { kept[account] = secret; count += 1 }
            return true
        }
        func get(account: String) -> String? { lock.withLock { kept[account] } }
        func remove(account: String) { lock.withLock { kept[account] = nil; count += 1 } }
    }

    private static let suite = "Build81SFTP"
    private let secrets = Secrets()
    private var port = 0
    private var key = ""
    private var store: SavedSFTPServers!
    private var connector: SFTPConnector!
    private var session: SFTPSession?

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["NX_SFTP_PORT"].flatMap(Int.init), let key = env["NX_SFTP_KEY"] else {
            throw XCTSkip("Requires the loopback SFTP fixture from Scripts/sftp_test_server.py")
        }
        self.port = port
        self.key = key
        let defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        store = SavedSFTPServers(defaults: defaults, secrets: secrets)
        connector = SFTPConnector(saved: store)
    }
    override func tearDown() async throws {
        await session?.disconnect()
        UserDefaults(suiteName: Self.suite)?.removePersistentDomain(forName: Self.suite)
    }

    /// A key that no server has.
    private func otherKey() -> String {
        let bytes = Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        return "ssh-ed25519 " + bytes.base64EncodedString()
    }
    private func saveServerWithAnotherKey(password: String) -> SavedSFTPServer {
        let old = otherKey()
        let server = SavedSFTPServer(host: "127.0.0.1", port: port, user: "fixture", authKind: .password,
                                     hostPublicKey: old, fingerprint: SFTPKeyTools.fingerprint(for: old), displayName: "Saved one")
        store.remember(server, secret: password)
        return server
    }
    private func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(nanoseconds: 20_000_000) }
        _ = try XCTUnwrap(done() ? true : nil, what)
    }

    /// The form shows another server when a saved one is tapped whose key has changed. Cancel changes nothing. "Replace & Trust
    /// Key" connects to the saved server with its own password, saves the new key, and leaves password and form as they are.
    func testTrustConnectsToTheSavedServerThatTheQuestionIsAbout() async throws {
        let server = saveServerWithAnotherKey(password: "simulator-only")
        let form = SavedSFTPServer(host: "other.invalid", port: 2022, user: "somebody", authKind: .password,
                                   hostPublicKey: "ssh-ed25519 AAAAother", fingerprint: "SHA256:other")
        let page = try Page(SFTPConnectionSheet(prefill: form, connector: connector) { _ in })
        defer { page.close() }
        let before = try await page.words()
        XCTAssertEqual(Array(before.prefix(3)), ["other.invalid", "2022", "somebody"])
        let kept = secrets.all, changes = secrets.changes

        for answer in ["Cancel", "Trust"] {
            XCTAssertTrue(connector.open(server) { self.session = $0 }, answer)
            try await wait(answer + ": the page asks") {
                page.question.map { $0.title == "Host Key Changed!" || $0.actions.contains { $0.title == "Replace & Trust Key" } } ?? false
            }
            let question = try XCTUnwrap(connector.question, answer)
            XCTAssertTrue(question.key.isMismatch, answer)
            XCTAssertEqual(question.key.fingerprint, SFTPKeyTools.fingerprint(for: key), answer)
            XCTAssertEqual([question.key.host, question.attempt.host], ["127.0.0.1", "127.0.0.1"], answer)
            XCTAssertEqual(store.all, [server], answer)
            if answer == "Cancel" { connector.question = nil } else { connector.trust(question) { self.session = $0 } }
            try await wait(answer + ": the question is gone") { page.question == nil && !self.connector.busy }
            if answer == "Cancel" {
                XCTAssertNil(session)
                XCTAssertNil(connector.error)
                XCTAssertEqual(store.all, [server], "Cancel changes nothing")
            }
            XCTAssertEqual(secrets.all, kept, answer)
            XCTAssertEqual(secrets.changes, changes, answer + ": the saved password isn't touched")
            let after = try await page.words()
            XCTAssertEqual(after, before, answer + ": the form")
        }

        let open = try XCTUnwrap(session, connector.error ?? "no connection")
        XCTAssertEqual([open.host, String(open.port), open.user], ["127.0.0.1", String(port), "fixture"])
        _ = try await Directory.list(.sftp(open, "/"))
        let saved = try XCTUnwrap(store.all.first)
        XCTAssertEqual(store.all.count, 1)
        XCTAssertEqual(SFTPKeyTools.fingerprint(for: saved.hostPublicKey), SFTPKeyTools.fingerprint(for: key))
        XCTAssertEqual(saved.fingerprint, SFTPKeyTools.fingerprint(for: key))
        XCTAssertEqual(saved.displayName, "Saved one")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        XCTAssertEqual(SavedSFTPServers(defaults: defaults, secrets: secrets).all, [saved], "it is there after the next start")
    }

    /// The new key is saved once the connection stands, not before.
    func testAKeyIsNotSavedWithoutAConnection() async throws {
        let server = saveServerWithAnotherKey(password: "wrong")
        XCTAssertTrue(connector.open(server) { self.session = $0 })
        try await wait("the question") { self.connector.question != nil }
        connector.trust(try XCTUnwrap(connector.question)) { self.session = $0 }
        try await wait("the try has ended") { !self.connector.busy }
        XCTAssertNil(session)
        XCTAssertNil(connector.question, "the new key was right, only the password wasn't")
        XCTAssertEqual(store.all, [server])
    }

    /// The server has the saved key and only the password is wrong. That is no changed key: nothing asks to replace it, and the page
    /// says what is wrong.
    func testAWrongPasswordIsNotAChangedKey() async throws {
        let server = SavedSFTPServer(host: "127.0.0.1", port: port, user: "fixture", authKind: .password, hostPublicKey: key,
                                     fingerprint: SFTPKeyTools.fingerprint(for: key), displayName: "Saved one")
        store.remember(server, secret: "wrong")
        XCTAssertTrue(connector.open(server) { self.session = $0 })
        try await wait("the try has ended") { !self.connector.busy }
        XCTAssertNil(connector.question)
        XCTAssertEqual(connector.error, "Authentication failed. Check your username and password.")
        XCTAssertNil(session)
        XCTAssertEqual(store.all, [server])
    }

    /// A server that was typed: "Remember this server" is the one of the try, also when the form says something else by then.
    func testAServerThatWasTypedIsSavedOnlyWithItsOwnSwitch() async throws {
        for remember in [false, true] {
            connector.connect(SFTPAttempt(host: "127.0.0.1", port: port, user: "fixture", auth: .password("simulator-only"),
                                          remembering: remember)) { self.session = $0 }
            try await wait("the question") { self.connector.question != nil }
            let question = try XCTUnwrap(connector.question)
            XCTAssertFalse(question.key.isMismatch)
            XCTAssertEqual(store.all, [], "nothing is saved before the answer")
            connector.trust(question) { self.session = $0 }
            try await wait("the connection") { !self.connector.busy }
            XCTAssertEqual(session?.user, "fixture", connector.error ?? "")
            await session?.disconnect()
            session = nil
            XCTAssertEqual(store.all.map(\.fingerprint), remember ? [SFTPKeyTools.fingerprint(for: key)] : [])
            XCTAssertEqual(Array(secrets.all.values), remember ? ["simulator-only"] : [])
        }
    }

    /// The page in a window of its own, tall enough for the whole form: a list only makes the rows that are in view.
    @MainActor private final class Page {
        private let window: UIWindow
        init(_ page: SFTPConnectionSheet) throws {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 402, height: 2400)
            window.rootViewController = UIHostingController(rootView: page)
            window.isHidden = false
        }
        func close() {
            window.isHidden = true
            window.rootViewController = nil
        }
        var question: UIAlertController? {
            var page = window.rootViewController
            while let next = page?.presentedViewController { page = next }
            return page as? UIAlertController
        }
        /// What the fields of the page show, from top to bottom.
        func words() async throws -> [String] {
            for _ in 0..<50 {
                window.layoutIfNeeded()
                if Self.fields(in: window).count > 3 { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            return Self.fields(in: window).sorted { $0.0.convert($0.0.bounds, to: window).minY < $1.0.convert($1.0.bounds, to: window).minY }.map(\.1)
        }
        private static func fields(in view: UIView) -> [(UIView, String)] {
            if let field = view as? UITextField { return [(field, field.text ?? "")] }
            if let field = view as? UITextView { return [(field, field.text ?? "")] }
            return view.subviews.flatMap { fields(in: $0) }
        }
    }
}

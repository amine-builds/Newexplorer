import SwiftUI
import UIKit
import XCTest
@testable import Newexplorer

/// NX081-xcode27: the pages "Add a PC" and "WebDAV server", opened for a saved server, show its address, its name and,
/// where it has one, its user. With Xcode 27 a start value at the declaration would have left them empty.
@MainActor
final class SavedServerPageTests: XCTestCase {
    func testASavedServerFillsItsPage() async throws {
        let server = SavedWebDAVServer(urlString: "http://192.168.1.50:8088/files", authKind: .basic, username: "fixture", displayName: "Study")
        let texts = try await fields(prefill: server, pcMode: true)
        XCTAssertEqual(texts.prefix(3), ["http://192.168.1.50:8088/files", "Study", "fixture"])
    }

    func testASavedServerWithoutSignInFillsItsPage() async throws {
        let server = SavedWebDAVServer(urlString: "http://192.168.1.51:8088", authKind: .none, username: "", displayName: nil)
        let texts = try await fields(prefill: server, pcMode: false)
        XCTAssertEqual(texts, ["http://192.168.1.51:8088", ""], "address and name, and no field for a user")
    }

    func testASavedPCFillsItsPage() async throws {
        let server = SavedWebDAVServer(urlString: "https://192.168.1.52:8443", authKind: .token, username: "", displayName: "Desk PC", isCompanion: true)
        // The saved PC decides the page, not the button it was opened with.
        let texts = try await fields(prefill: server, pcMode: false)
        XCTAssertEqual(texts, ["https://192.168.1.52:8443", "Desk PC", ""], "address, name and the empty token")
    }

    func testANewPageIsEmpty() async throws {
        let pc = try await fields(prefill: nil, pcMode: true)
        XCTAssertEqual(pc, ["", "", ""])
        let server = try await fields(prefill: nil, pcMode: false)
        XCTAssertEqual(server, ["", "", "", ""], "address, name, user and password")
    }

    /// Build 81: a tap on a server that was found on the Wi-Fi empties the password only when the form holds another address.
    func testAnAddressIsTheSameHoweverItIsWritten() {
        let found = "http://192.168.1.50:8088"
        for typed in ["http://192.168.1.50:8088", "http://192.168.1.50:8088/", " HTTP://192.168.1.50:8088 ", "192.168.1.50:8088", "http://192.168.1.50:8088/?a=b"] {
            XCTAssertTrue(WebDAVSession.isSameAddress(typed, found), typed)
        }
        XCTAssertTrue(WebDAVSession.isSameAddress("https://Study.local:8443", "https://study.LOCAL:8443"))
        for typed in ["", "http://192.168.1.50", "http://192.168.1.51:8088", "http://192.168.1.50:8443", "https://192.168.1.50:8088", "http://192.168.1.50:8088/files", "not an address", "ftp://192.168.1.50:8088"] {
            XCTAssertFalse(WebDAVSession.isSameAddress(typed, found), typed)
        }
    }

    /// Build 81: the password in a form counts for the address it was typed with, also when that address was deleted afterwards.
    func testASecretStaysWithItsAddress() {
        var owner = SecretOwner()
        owner.note(address: "", secret: "typed first")
        XCTAssertEqual(owner.address(in: ""), "", "typed before any address was there: it may go to the server that is tapped")
        owner.note(address: " http://one:8088 ", secret: "typed first")
        XCTAssertEqual(owner.address(in: "http://two:8088"), "http://two:8088", "what stands in the field counts")
        owner.note(address: "", secret: "typed first")
        XCTAssertEqual(owner.address(in: " "), "http://one:8088", "the field was emptied, and the secret is still there")
        owner.note(address: "", secret: "typed first, and changed")
        XCTAssertEqual(owner.address(in: ""), "http://one:8088")
        owner.note(address: "", secret: "")
        owner.note(address: "", secret: "a new one")
        XCTAssertEqual(owner.address(in: ""), "", "the old secret is gone, so nothing is left of its address")
    }

    /// What the text fields of the page show, from top to bottom.
    private func fields(prefill: SavedWebDAVServer?, pcMode: Bool) async throws -> [String] {
        let page = UIHostingController(rootView: WebDAVConnectionSheet(prefill: prefill, pcMode: pcMode) { _ in })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        // Tall enough for the whole form: a list only makes the rows that are in view.
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 2400)
        window.rootViewController = page
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        var found: [UITextField] = []
        for _ in 0..<50 {
            window.layoutIfNeeded()
            found = Self.textFields(in: window)
            if found.count > 1 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        found = Self.textFields(in: window)
        return found.sorted { $0.convert($0.bounds, to: window).minY < $1.convert($1.bounds, to: window).minY }.map { $0.text ?? "" }
    }

    private static func textFields(in view: UIView) -> [UITextField] {
        (view as? UITextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }
}

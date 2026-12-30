import XCTest
@testable import Newexplorer

/// Build 85: this iPhone's own server answers a trusted PC about the iPhone and takes a text from it. The PIN isn't enough for that.
@MainActor
final class DeviceServerTests: XCTestCase {
    private let key = "device-server-key-0123456789abcdefghijklmnop"
    private let pc = String(repeating: "AB", count: 32)

    override func tearDown() {
        TrustedPCKeys.shared.set([])
        TextsFromPCs.shared.keep([])
        super.tearDown()
    }

    func testDetailsAndTextOnlyForATrustedPC() async throws {
        let bridge = USBBridgeService.shared
        bridge.stop()
        try bridge.start(iphonePort: 0, reversePort: 0)
        defer { bridge.stop() }
        let port = bridge.iphonePort, pin = bridge.pairingPin
        TrustedPCKeys.shared.set(owned: [(key, pc)])
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func send(_ path: String, _ method: String = "GET", secret: String, item: String? = nil, body: Data? = nil) async throws -> (Data, Int) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            request.httpBody = body
            request.setValue(secret, forHTTPHeaderField: "X-NX-Pin")
            if let item { request.setValue(item, forHTTPHeaderField: PassedText.header) }
            let (data, answer) = try await client.data(for: request)
            return (data, try XCTUnwrap(answer as? HTTPURLResponse).statusCode)
        }
        let device = "/_nx_usb/device", clipboard = "/_nx_usb/clipboard", item = "0123456789abcdef"

        // The caps say that both are here.
        let (caps, _) = try await send("/_nx_usb/caps", secret: pin)
        let words = try XCTUnwrap((JSONSerialization.jsonObject(with: caps) as? [String: Any])?["features"] as? [String])
        XCTAssertTrue(words.contains("device-v1") && words.contains("clipboard-v1"))

        // The PIN opens the shared places, and neither of these.
        let noDevice = try await send(device, secret: pin).1, noText = try await send(clipboard, "POST", secret: pin, item: item, body: Data("x".utf8)).1
        XCTAssertEqual([noDevice, noText], [403, 403])
        let nobody = try await send(device, secret: "wrong").1
        XCTAssertEqual(nobody, 401)
        XCTAssertTrue(TextsFromPCs.shared.items.isEmpty)

        // The trusted PC gets what is agreed.
        let (body, status) = try await send(device, secret: key)
        XCTAssertEqual(status, 200)
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(answer["system"] as? String, "ios")
        XCTAssertFalse((answer["model"] as? String ?? "").isEmpty)
        XCTAssertNil(answer["name"])
        XCTAssertNil(answer["network"])
        XCTAssertGreaterThan(answer["total"] as? Int64 ?? 0, 0)

        // A text: once, whole, and only one that fits.
        let long = String(repeating: "Grüße, ", count: 9000)
        for _ in 0..<2 {
            let sent = try await send(clipboard, "POST", secret: key, item: item, body: Data(long.utf8)).1
            XCTAssertEqual(sent, 200)
        }
        XCTAssertEqual(TextsFromPCs.shared.items[pc]?.text, long)
        TextsFromPCs.shared.taken(item)
        let again = try await send(clipboard, "POST", secret: key, item: item, body: Data(long.utf8)).1
        XCTAssertEqual(again, 200)
        XCTAssertNil(TextsFromPCs.shared.items[pc], "it was copied already")
        let codes = [try await send(clipboard, "POST", secret: key, body: Data("x".utf8)).1,
                     try await send(clipboard, "POST", secret: key, item: "0123456789abcdee", body: Data("  \n".utf8)).1,
                     try await send(clipboard, "POST", secret: key, item: "0123456789abcdee", body: Data([0xFF, 0xFE, 0x00])).1,
                     try await send(clipboard, "POST", secret: key, item: "0123456789abcdee", body: Data(repeating: 0x78, count: PassedText.mostCharacters + 1)).1]
        XCTAssertEqual(codes, [400, 400, 400, 413])
        XCTAssertNil(TextsFromPCs.shared.items[pc])
    }
}

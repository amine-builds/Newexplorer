import Security
import XCTest
@testable import Newexplorer

/// Build 86: what only runs with the iPhone's own network and Keychain. No test calls an address in the internet: it has to be refused
/// before anything is sent. The door itself is tried on the PC's side (`Companion/src/away/door/tests.rs`).
final class Build86WayTests: XCTestCase {
    /// No password, no token, and not even a question without one.
    func testB86NothingGoesUnencryptedIntoTheInternet() async {
        for auth in [WebDAVAuth.basic(username: "name", password: "secret"), .token("K7JK-8BAZ-577T"), .none] {
            for address in ["http://203.0.113.7:8080/dav", "203.0.113.7:8080", "http://dav.example.com", "HTTP://dav.example.com/files", "http://0xCB007107"] {
                let began = ProcessInfo.processInfo.systemUptime
                do {
                    let session = try await WebDAVSession.connect(url: address, link: .wifi, auth: auth)
                    session.disconnect()
                    XCTFail(address)
                } catch { XCTAssertEqual(error.localizedDescription, PlainHTTP.refused, address) }
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - began, 1, "it asks nobody")
            }
        }
    }

    /// A server at home that sends the app on to the internet without encryption.
    func testB86AServerCantSendTheAppOnWithoutEncryption() async throws {
        let server = try PlainWebDAVServer()
        defer { server.stop() }
        server.write("/a.txt", "hello")
        let session = try await server.start()
        defer { session.disconnect() }
        server.way = { $0.method == "PROPFIND" ? .sendsTo("http://203.0.113.7/dav/") : nil }
        do { _ = try await session.entries("/"); XCTFail("it went on") } catch { XCTAssertEqual(error.localizedDescription, PlainHTTP.refusedRedirect) }
        server.way = nil
        let rows = try await session.entries("/")
        XCTAssertEqual(rows.map(\.name), ["a.txt"], "the server itself stays open")
    }

    /// From outside there is no way without the key, whoever asks for it, and a key goes nowhere else.
    func testB86NoWayFromOutsideWithoutTheKey() async {
        do {
            _ = try await WebDAVSession.connect(url: "https://203.0.113.7:28431", link: .away, auth: .token("x"), pinnedCertSHA256: String(repeating: "A", count: 64))
            XCTFail("without a key")
        } catch { XCTAssertEqual(error.localizedDescription, AwayWords.isOff) }
        let server = SavedWebDAVServer(urlString: "https://192.168.1.50:8443", authKind: .token, username: "", pinnedCertSHA256: String(repeating: "A", count: 64), isCompanion: true)
        do { _ = try await AwayWay.open(server); XCTFail("before Face ID") } catch { XCTAssertEqual(error.localizedDescription, AwayWords.locked) }
    }

    /// Info.plist names the public addresses one block at a time, so that what was so at home stays so: there iOS still knows only its own
    /// rule for local networks.
    func testB86InfoPlistNamesThePublicAddressesAndNoneAtHome() throws {
        let setting = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any])
        XCTAssertEqual(setting["NSAllowsLocalNetworking"] as? Bool, true)
        XCTAssertNil(setting["NSAllowsArbitraryLoads"])
        let blocks = try XCTUnwrap(setting["NSExceptionDomains"] as? [String: [String: Any]])
        var ranges: [ClosedRange<UInt32>] = []
        for (name, rules) in blocks {
            let parts = name.split(separator: "/"), ip = try XCTUnwrap(PlainHTTP.ipv4(String(parts[0])), name), bits = try XCTUnwrap(UInt32(parts[1]), name)
            let first = ip.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, size = UInt32.max >> bits
            XCTAssertEqual(first & size, 0, name)
            ranges.append(first...(first | size))
            XCTAssertEqual(rules.keys.sorted(), ["NSExceptionAllowsInsecureHTTPLoads"], name)
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        for (one, next) in zip(ranges, ranges.dropFirst()) { XCTAssertLessThan(one.upperBound, next.lowerBound) }
        func isNamed(_ ip: [UInt8]) -> Bool {
            let number = ip.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return ranges.contains { $0.contains(number) }
        }
        // The first and the last address of each block of 65536, up to where the addresses for one computer end.
        for a in UInt8(1)...223 {
            for b in UInt8.min...255 {
                for ip in [[a, b, 0, 0], [a, b, 255, 255]] { XCTAssertEqual(isNamed(ip), !PlainHTTP.isHomeIPv4(ip), "\(ip)") }
            }
        }
        XCTAssertNotNil(Bundle.main.object(forInfoDictionaryKey: "NSFaceIDUsageDescription"), "without it the app ends when it asks")
    }

    /// The real Keychain, where the test app may use it. The PC's certificate is missing here, so the last step is only tried with a wrong one.
    func testB86TheKeyInTheKeychain() throws {
        let store = AwayKeychain.shared, number = "test" + AwayKey.newNumber()
        defer { store.remove(number) }
        let publicKey: String
        do { publicKey = try store.make(number) } catch { throw XCTSkip("This test app has no Keychain.") }
        XCTAssertEqual(publicKey.count, 130)
        XCTAssertTrue(publicKey.hasPrefix("04") && publicKey.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertNotEqual(try store.make(number), publicKey, "a new one each time")
        XCTAssertThrowsError(try store.keep(Data([1, 2, 3]), number))
        XCTAssertNil(store.identity(Data([1, 2, 3])))
    }

    func testB86ANameBecomesItsAddress() async {
        let address = await AwayWay.ipv4(of: "203.0.113.7"), here = await AwayWay.ipv4(of: "localhost"), nothing = await AwayWay.ipv4(of: "nothing.invalid", within: 5)
        XCTAssertEqual([address, here], ["203.0.113.7", "127.0.0.1"])
        XCTAssertNil(nothing)
        XCTAssertEqual(AwayWay.url("203.0.113.7", 28_431, path: "/"), "https://203.0.113.7:28431")
        XCTAssertEqual(AwayPass.withColons("ABCDEF"), "AB:CD:EF")
    }
}

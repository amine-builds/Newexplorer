import XCTest
@testable import Newexplorer

/// Build 85, My devices: what a PC and this iPhone tell each other, and the texts between them.
@MainActor
final class DeviceDetailsTests: XCTestCase {
    private func pc(_ json: String) -> PCDetails? { PCDetails(Data(json.utf8)) }

    private let laptop = """
    {"system":"windows","kind":"laptop","name":"Living-room PC","maker":"Example","model":"Example Book 15","os":"Windows 11 Pro","os_version":"25H2",
     "processor":"Example CPU 9","memory_gb":16,"drives":[{"letter":"C","free":212000000000,"total":476000000000,"windows":true,"shared":false},
     {"letter":"D","free":1000000000000,"total":2000000000000,"windows":false,"shared":true}],
     "battery":{"percent":82,"charging":true,"plugged":true},"link":{"kind":"wifi","mbps":866},"companion":"2.0.85"}
    """

    func testAPCWithEverything() throws {
        let d = try XCTUnwrap(pc(laptop))
        XCTAssertTrue(d.laptop)
        XCTAssertEqual(d.modelWords, "Example Book 15", "the maker isn't said twice")
        XCTAssertEqual(d.windowsWords, "Windows 11 Pro, 25H2")
        XCTAssertEqual([d.memoryGB, d.mbps], [16, 866])
        XCTAssertEqual(d.battery?.words, "82 %, charging")
        XCTAssertEqual(d.drives.map(\.title), ["C: Windows", "D: shared"])
        XCTAssertEqual(d.mainDrive?.letter, "D")
        XCTAssertEqual(d.drives[1].used, 0.5, accuracy: 0.001)
        XCTAssertEqual(try JSONDecoder().decode(PCDetails.self, from: JSONEncoder().encode(d)), d)
    }

    /// A self-built PC without a battery and without a name of its model: no line, and no wrong one.
    func testAPCThatSaysLittle() throws {
        let d = try XCTUnwrap(pc(#"{"system":"windows","kind":"desktop","name":"PC","drives":[],"link":{"kind":"usb"},"companion":"2.0.85"}"#))
        XCTAssertFalse(d.laptop)
        XCTAssertNil(d.modelWords)
        XCTAssertNil(d.windowsWords)
        XCTAssertNil(d.battery)
        XCTAssertNil(d.mainDrive)
        XCTAssertEqual(pc(#"{"maker":"Example"}"#)?.modelWords, "Example")
    }

    /// Whatever stands in the answer, only what fits comes in.
    func testAnAnswerThatDoesNotFit() throws {
        let d = try XCTUnwrap(pc(#"""
        {"kind":7,"maker":"  Two\n lines\u0000 ","model":"","memory_gb":-4,"os":["x"],
         "drives":[{"letter":"C","free":9,"total":5},{"letter":"c","free":1,"total":5},{"letter":"\\\\server","free":1,"total":5},{"letter":"E","free":"1","total":5},
                   {"letter":"F","free":0,"total":0},{"letter":"G","free":1,"total":5},{"letter":"G","free":2,"total":5}],
         "battery":{"percent":180},"link":{"kind":"satellite","mbps":0}}
        """#))
        XCTAssertEqual(d.maker, "Two lines")
        XCTAssertEqual([d.model, d.os, d.link], [nil, nil, nil])
        XCTAssertNil(d.memoryGB)
        XCTAssertNil(d.battery)
        XCTAssertNil(d.mbps)
        XCTAssertEqual(d.drives, [PCDetails.Drive(letter: "G", free: 1, total: 5, windows: false, shared: false)])
        XCTAssertEqual(pc(#"{"battery":{"percent":1}}"#)?.battery?.percent, 1)
        XCTAssertEqual(pc(#"{"battery":{"percent":0}}"#)?.battery?.percent, 0)
        XCTAssertNil(pc("[]"))
        XCTAssertNil(pc("no"))
        XCTAssertNil(pc(#"{"model":""# + String(repeating: "x", count: PCDetails.mostBytes) + #""}"#), "a long answer isn't read")
    }

    // MARK: What the iPhone says

    private func phone(battery: Int? = 76, hot: Bool = false) -> PhoneDetails {
        PhoneDetails(model: "iPhone18,3", os: "27.2.1", app: "2.0.85", free: 112_000_000_000, total: 255_900_000_000, memory: 7_900_000_000,
                     battery: battery, charging: true, hot: hot, shares: ["icloud_drive", "photos", "someone's folder"], folders: 2)
    }

    /// Nothing that says who has this iPhone, and no name of a folder.
    func testTheIPhonesAnswerHoldsOnlyWhatIsAgreed() throws {
        let json = phone().json
        XCTAssertEqual(Set(json.keys), ["system", "maker", "model", "os", "app", "hot", "shares", "folders", "free", "total", "memory", "battery", "charging"])
        XCTAssertEqual(json["shares"] as? [String], ["photos", "icloud_drive"], "in the order of the server's list, and nothing else")
        XCTAssertEqual(json["system"] as? String, "ios")
        let bytes = try JSONSerialization.data(withJSONObject: json)
        XCTAssertLessThan(bytes.count, 16 * 1024)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("folder\""))
        let less = phone(battery: nil).json
        XCTAssertNil(less["battery"])
        XCTAssertNil(less["charging"])
    }

    // MARK: Words

    func testTimesAndSizes() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int) -> Date { calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h))! }
        let now = at(2026, 12, 30, 0)
        XCTAssertTrue(DeviceWords.time(at(2026, 12, 30, 0), now: now, calendar: calendar).hasPrefix("today, "))
        XCTAssertTrue(DeviceWords.time(at(2026, 12, 29, 23), now: now, calendar: calendar).hasPrefix("yesterday, "), "an hour ago, but yesterday")
        XCTAssertFalse(DeviceWords.time(at(2026, 11, 12, 9), now: now, calendar: calendar).contains("2026"))
        XCTAssertTrue(DeviceWords.time(at(2025, 11, 12, 9), now: now, calendar: calendar).contains("2025"))
        XCTAssertFalse(DeviceWords.size(-1).contains("-"))
    }

    // MARK: The last that was seen

    func testThePageStaysWithThePCsCertificate() throws {
        let name = "DeviceDetailsTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let a = String(repeating: "A", count: 64), b = String(repeating: "B", count: 64)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let pages = PCPages(defaults: defaults)
        XCTAssertEqual(pages.page(a), PCPages.Page())
        XCTAssertEqual(pages.page(nil), PCPages.Page())
        pages.here(a, way: "usb", now: start)
        pages.here(a, way: "usb", now: start.addingTimeInterval(5))
        XCTAssertEqual(pages.page(a).seen, start, "not written every few seconds")
        pages.here(a, way: "wifi", now: start.addingTimeInterval(6))
        XCTAssertEqual([pages.page(a).way], ["wifi"])
        pages.here(a, way: "wifi", now: start.addingTimeInterval(70))
        pages.here(b, way: "wifi", now: start)
        pages.took(try XCTUnwrap(pc(laptop)), of: a, now: start.addingTimeInterval(71))

        let again = PCPages(defaults: defaults)
        XCTAssertEqual(again.page(a).seen, start.addingTimeInterval(70))
        XCTAssertEqual(again.page(a).details?.drives.count, 2)
        again.keep([a])
        XCTAssertEqual(Set(PCPages(defaults: defaults).pages.keys), [a])
    }

    // MARK: Texts

    func testWhatMayBeSent() {
        XCTAssertNil(PassedText.check("https://example.com/a"))
        XCTAssertEqual(PassedText.check(" \n\t"), .empty)
        XCTAssertNil(PassedText.check(String(repeating: "ü", count: PassedText.mostCharacters)))
        XCTAssertEqual(PassedText.check(String(repeating: "x", count: PassedText.mostCharacters + 1)), .tooLong)
        let number = PassedText.newNumber()
        XCTAssertEqual(PassedText.number(number), number)
        XCTAssertNotEqual(number, PassedText.newNumber())
        for bad in [nil, "", "short", "0123456789abcde", "0123456789abcdef\r\nX: y", "0123456789-abcdef0", String(repeating: "a", count: 65)] { XCTAssertNil(PassedText.number(bad)) }
        XCTAssertNil(PassedText.words(status: 200, error: nil, pc: "PC"))
        XCTAssertTrue(PassedText.words(status: 403, error: "not_allowed", pc: "PC")!.contains("Text in both directions"))
        XCTAssertTrue(PassedText.words(status: 404, error: nil, pc: "PC")!.contains("Update"))
        XCTAssertTrue(PassedText.words(status: 413, error: "too_long", pc: "PC")!.contains("100,000"))
        XCTAssertNotNil(PassedText.words(status: 500, error: nil, pc: "PC"))
    }

    /// While a text is on its way nothing is written over it. After a failed try the same text keeps its number, another one gets its own.
    func testB85ATextOnItsWayCannotBeChanged() {
        var draft = TextDraft()
        XCTAssertTrue(draft.write("first"))
        let number = draft.number
        XCTAssertFalse(draft.write("first"))
        XCTAssertEqual(draft.number, number, "a second try")
        draft.isOnItsWay = true
        XCTAssertFalse(draft.write("a newer one"))
        XCTAssertEqual(draft.text, "first")
        XCTAssertEqual(draft.number, number)
        draft.isOnItsWay = false
        XCTAssertTrue(draft.write("a newer one"))
        XCTAssertNotEqual(draft.number, number)
    }

    func testATextFromAPCComesOnceAndEnds() {
        let texts = TextsFromPCs(), start = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(texts.receive("0123456789abcdef", text: "one", from: "A", now: start))
        XCTAssertFalse(texts.receive("0123456789abcdef", text: "one", from: "A", now: start), "the PC tried again")
        XCTAssertTrue(texts.receive("0123456789abcdee", text: "other", from: "B", now: start))
        XCTAssertTrue(texts.receive("0123456789abcded", text: "two", from: "A", now: start))
        XCTAssertEqual(texts.items["A"]?.text, "two", "the newest one is the one in the bar")
        texts.taken("0123456789abcded")
        XCTAssertNil(texts.items["A"])
        XCTAssertFalse(texts.receive("0123456789abcded", text: "two", from: "A", now: start))
        XCTAssertNil(texts.items["A"], "copied is copied")
        texts.expire(now: start.addingTimeInterval(TextsFromPCs.lasts - 1))
        XCTAssertNotNil(texts.items["B"])
        texts.expire(now: start.addingTimeInterval(TextsFromPCs.lasts))
        XCTAssertTrue(texts.items.isEmpty)
        texts.receive("0123456789abcdaa", text: "x", from: "B", now: start)
        texts.keep(["A"])
        XCTAssertTrue(texts.items.isEmpty, "the trust has ended")
        for n in 0..<40 { texts.receive("0123456789abcd\(100 + n)", text: "x", from: "A", now: start) }
        XCTAssertFalse(texts.receive("0123456789abcd139", text: "x", from: "A", now: start))
    }
}

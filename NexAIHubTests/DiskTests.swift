import XCTest
@testable import NexAIHub

final class DiskTests: XCTestCase {
    func testPathsOfWindows() {
        XCTAssertEqual(LaptopPath.steps("C:\\AI\\Projects").map(\.path), ["C:\\", "C:\\AI", "C:\\AI\\Projects"])
        XCTAssertEqual(LaptopPath.steps("C:\\AI\\Projects").map(\.name), ["C:", "AI", "Projects"])
        XCTAssertEqual(LaptopPath.steps("C:\\").map(\.path), ["C:\\"])
        XCTAssertEqual(LaptopPath.steps("\\\\nas\\share\\a").map(\.path), ["\\\\nas\\share", "\\\\nas\\share\\a"])
        XCTAssertNil(LaptopPath.parent("C:\\"))
        XCTAssertEqual(LaptopPath.parent("C:\\a.txt"), "C:\\")
        XCTAssertEqual(LaptopPath.join("C:\\", "AI"), "C:\\AI")
        XCTAssertEqual(LaptopPath.join("C:\\AI", "x"), "C:\\AI\\x")
        XCTAssertEqual(LaptopPath.name("C:\\AI\\x.txt"), "x.txt")
        XCTAssertEqual(LaptopPath.name("C:\\"), "C:")
    }

    func testPathsOfUnix() {
        XCTAssertEqual(LaptopPath.steps("/Users/me").map(\.path), ["/", "/Users", "/Users/me"])
        XCTAssertNil(LaptopPath.parent("/"))
        XCTAssertEqual(LaptopPath.parent("/a"), "/")
        XCTAssertEqual(LaptopPath.join("/", "a"), "/a")
    }

    func testDays() {
        func day(_ name: String, on: Double = 0, requests: Int = 0) -> UsageDay {
            UsageDay(day: name, requests: requests, promptTokens: 0, outputTokens: 0, gpuWh: 0, onS: on)
        }
        let days = [day("2027-01-01"), day("2027-01-02", on: 7200), day("2027-01-03")]
        XCTAssertEqual(DaysPage.known(days).map(\.day), ["2027-01-02", "2027-01-03"])
        XCTAssertTrue(DaysPage.known([day("2027-01-01")]).isEmpty)
        XCTAssertEqual(DaysPage.Measure.hours.value(days[1], cents: 0), 2)
        XCTAssertEqual(DaysPage.Measure.heat.total([40, 81, 60]), 81)
        XCTAssertEqual(DaysPage.Measure.hours.text(190), "190 h")
        let table = DaysPage.table(days).split(separator: "\n")
        XCTAssertEqual(table.count, 4)
        XCTAssertEqual(table[0].split(separator: ",", omittingEmptySubsequences: false).count, table[2].split(separator: ",", omittingEmptySubsequences: false).count)
        XCTAssertEqual(InsidePage.groups.flatMap(\.pages).count, InsidePage.allCases.count)
    }

    func testOrder() {
        let items = [DiskItem(name: "b10.txt", path: "1", size: 5, modified: 30), DiskItem(name: "b2.TXT", path: "2", size: 50, modified: 20),
                     DiskItem(name: "z", path: "3", folder: true, modified: 10), DiskItem(name: "a.zip", path: "4", size: 1, modified: 40)]
        func order(_ sort: DiskSort, reversed: Bool = false, folders: Bool = true) -> [String] {
            DiskSort.sorted(items, by: sort, reversed: reversed, foldersFirst: folders).map(\.name)
        }
        XCTAssertEqual(order(.name), ["z", "a.zip", "b2.TXT", "b10.txt"])
        XCTAssertEqual(order(.name, reversed: true), ["z", "b10.txt", "b2.TXT", "a.zip"])
        XCTAssertEqual(order(.size, folders: false), ["b2.TXT", "b10.txt", "a.zip", "z"])
        XCTAssertEqual(order(.date, folders: false).first, "a.zip")
        XCTAssertEqual(order(.kind), ["z", "b2.TXT", "b10.txt", "a.zip"])
    }

    func testFrameHeader() throws {
        let frame = try BridgeJSON.decoder.decode(ScreenFrameInfo.self, from: Data(#"{"n":"ab","state":"ok","width":2560,"height":1600,"pointer":[0.5,0.25],"part":[0,0,1,1]}"#.utf8))
        XCTAssertEqual(frame.pointer, [0.5, 0.25])
        let sent = try BridgeJSON.encoder.encode(ScreenInput(screen: 0, events: [.press("c", ["ctrl"]), .down("left")]))
        let text = String(decoding: sent, as: UTF8.self)
        XCTAssertTrue(text.contains(#""do":"key""#) && text.contains(#""with":["ctrl"]"#), text)
    }

    func testWingetNeverRunsAName() {
        XCTAssertEqual(WingetCommand.remove("It's; rm x"), "winget uninstall --name 'It''s; rm x' --exact --accept-source-agreements")
        XCTAssertTrue(WingetCommand.update("Git.Git").contains("--id 'Git.Git' --exact"))
    }

    /// The phone and the laptop agree on what an error is.
    func testLogLevels() {
        for line in ["2026 ERROR x", "build failed", "thread 'x' panicked at"] { XCTAssertEqual(LogLevel.of(line), .bad, line) }
        for line in ["WARNING: y", "no error but a warning here"] { XCTAssertEqual(LogLevel.of(line), .warn, line) }
        for line in ["0 errors, 3 warnings", "error: none", "done, failed=0", "mirror terror", ""] { XCTAssertEqual(LogLevel.of(line), .plain, line) }
    }

    func testTimelineGroups() {
        func event(_ kind: String, _ level: String = "info") -> TimelineEvent { TimelineEvent(n: 1, t: 0, kind: kind, level: level, text: "") }
        XCTAssertEqual(event("files").group, .files)
        XCTAssertEqual(event("update").group, .updates)
        XCTAssertEqual(event("something new").group, .other)
    }

    /// Cards arranged before 5.3 get the tools once, and only once.
    @MainActor
    func testToolsCardComesOnce() throws {
        let name = "tools-card-test"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(["recent"], forKey: "settings.homeCards")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.homeCards, [.tools, .recent])
        settings.homeCards = [.recent]
        XCTAssertEqual(SettingsStore(defaults: defaults).homeCards, [.recent])
    }
}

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
}

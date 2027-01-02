import XCTest
@testable import NexAIHub

/// 6.0: settings of the engines, presets, the live view.
@MainActor
final class EngineTests: XCTestCase {
    private func setting(_ key: String, _ value: String?, unit: String = "", kind: String = "number") -> EngineSetting {
        EngineSetting(key: key, name: key, about: "", help: "", group: "Memory", unit: unit, kind: kind, options: [], value: value)
    }

    func testValuesInPlainWords() {
        XCTAssertEqual(setting("max-context", "262144", unit: "tokens").shown, "256K")
        XCTAssertEqual(setting("vram-reserve-mib", "700", unit: "MB").shown, "700 MB")
        XCTAssertEqual(setting("cache-ram", "8192", unit: "MB").shown, "8 GB")
        XCTAssertEqual(setting("parallel", nil).shown, "Normal")
        XCTAssertEqual(setting("lazy", "true", kind: "switch").shown, "On")
        XCTAssertEqual(setting("fit", "off", kind: "onoff").shown, "Off")
        XCTAssertEqual(setting("kv", "nvfp4", kind: "choice").shown, "nvfp4")
    }

    /// "Back to normal" has to arrive as null, not be left out.
    func testChangeKeepsNull() throws {
        let data = try BridgeJSON.encoder.encode(EngineChange(values: ["max-context": "8192", "kv": nil]))
        let all = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let values = try XCTUnwrap(all["values"] as? [String: Any])
        XCTAssertEqual(values["max-context"] as? String, "8192")
        XCTAssertTrue(values["kv"] is NSNull)
        XCTAssertNil(all["model"])
    }

    func testPresetThereAndBack() throws {
        let text = #"{"active": "fast", "list": [{"id": "fast", "name": "Fast", "icon": "zap", "about": "Short", "values": {"basalt": {"max-context": "32768", "kv": null}, "llamaserver": {}}}]}"#
        let list = try BridgeJSON.decoder.decode(PresetList.self, from: Data(text.utf8))
        let fast = try XCTUnwrap(list.list.first)
        XCTAssertEqual(fast.symbol, "bolt")
        XCTAssertEqual(fast.values["basalt"]?.count, 2)
        let again = try BridgeJSON.decoder.decode(ModelPreset.self, from: BridgeJSON.encoder.encode(fast))
        XCTAssertEqual(again, fast)
    }

    func testLiveView() throws {
        let text = #"{"t": 1, "model": {"asks": [{"id": 3, "who": "Hermes", "since": 5, "tokens": 12, "tps": 71.5, "state": "writing", "can_stop": true}], "line": [0, 70.5], "last": null, "memory": {"ram_mb": 15000, "vram_mb": null}, "gate": true}}"#
        let sample = try BridgeJSON.decoder.decode(SystemSample.self, from: Data(text.utf8))
        XCTAssertEqual(sample.model?.asks.first?.who, "Hermes")
        XCTAssertEqual(sample.model?.asks.first?.canStop, true)
        XCTAssertEqual(sample.model?.memory?.ramMb, 15000)
        XCTAssertNil(try BridgeJSON.decoder.decode(SystemSample.self, from: Data(#"{"t": 1}"#.utf8)).model, "an older bridge")
    }

    func testWhatIsOpenedWhere() {
        let router = AppRouter()
        router.openService("basalt")
        XCTAssertEqual(router.tab, .laptop)
        XCTAssertEqual(router.laptopPath, [.services, .service("basalt")])
        router.openTerminal()
        XCTAssertEqual(router.laptopPath, [.run])
        XCTAssertEqual(router.terminalDraft, "")
    }
}

import XCTest
@testable import NexAIHub

final class PresetTests: XCTestCase {
    func testBuiltInsHaveStableUniqueIDs() {
        XCTAssertEqual(PresetLibrary.builtIns.count, 4)
        let ids = Set(PresetLibrary.builtIns.map(\.id))
        XCTAssertEqual(ids.count, 4)
        XCTAssertTrue(PresetLibrary.builtIns.allSatisfy(\.builtIn))
    }

    func testDefaultPresetIsEmptyParams() {
        XCTAssertTrue(PresetLibrary.defaultPreset.params.isEmpty)
        XCTAssertNil(PresetLibrary.defaultPreset.systemPrompt)
    }

    func testCodingPresetIsLowTemperature() {
        XCTAssertLessThan(PresetLibrary.coding.params.temperature ?? 1, 0.5)
        XCTAssertNotNil(PresetLibrary.coding.systemPrompt)
    }

    func testOnlySetParamsEncode() throws {
        let params = GenerationParams(temperature: 0.7)
        let data = try BridgeJSON.encoder.encode(params)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["temperature"] as? Double, 0.7)
        XCTAssertNil(json?["top_p"])
        XCTAssertNil(json?["max_tokens"])
    }

    func testEmptyParamsEncodeAsEmptyObject() throws {
        let data = try BridgeJSON.encoder.encode(GenerationParams.empty)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?.count, 0)
    }

    func testSnakeCaseParamKeys() throws {
        let params = GenerationParams(topP: 0.9, repeatPenalty: 1.1, maxTokens: 512)
        let data = try BridgeJSON.encoder.encode(params)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["top_p"] as? Double, 0.9)
        XCTAssertEqual(json?["repeat_penalty"] as? Double, 1.1)
        XCTAssertEqual(json?["max_tokens"] as? Int, 512)
    }
}
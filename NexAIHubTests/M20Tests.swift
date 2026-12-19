import XCTest
import UIKit
@testable import NexAIHub

// MARK: - M20Tests

/// M20 pure-logic tests: chart series mapping, uptime formatting,
/// command drafts, event stream decoding, QR generation.
final class M20Tests: XCTestCase {

    // MARK: StatsChartSeries

    func testChartSeriesMapping() {
        let sample = SystemSample(
            t: 100,
            gpu: GpuSample(name: "g", utilPct: 10,
                           vramUsedMb: 2048, vramTotalMb: 8192,
                           tempC: 61, powerW: 30),
            cpuPct: 42,
            ramUsedMb: 8192,
            ramTotalMb: 16384,
            ramAvailableMb: 6144,
            battery: BatterySample(percent: 55, charging: true, onAc: true))
        XCTAssertEqual(StatsChartSeries.ram.value(for: sample), 6144)
        XCTAssertEqual(StatsChartSeries.cpu.value(for: sample), 42)
        XCTAssertEqual(StatsChartSeries.gpuTemp.value(for: sample), 61)
        XCTAssertEqual(StatsChartSeries.vramUsed.value(for: sample), 2048)
        XCTAssertEqual(StatsChartSeries.battery.value(for: sample), 55)
    }

    func testChartSeriesNilSafe() {
        let empty = SystemSample(t: 1)
        for series in StatsChartSeries.allCases {
            XCTAssertNil(series.value(for: empty))
        }
    }

    // MARK: Uptime

    func testUptimeString() {
        XCTAssertEqual(SettingsRootView.uptimeString(59), "0m")
        XCTAssertEqual(SettingsRootView.uptimeString(600), "10m")
        XCTAssertEqual(SettingsRootView.uptimeString(3600), "1h 0m")
        XCTAssertEqual(SettingsRootView.uptimeString(90_000), "1d 1h")
    }

    // MARK: CommandDraft

    func testCommandDraftFromExisting() {
        let info = CommandInfo(id: "free-space", name: "Disk free space",
                               command: "Get-CimInstance ...", cwd: "C:\\",
                               confirm: true, timeoutS: 60)
        let draft = CommandDraft(existing: info)
        XCTAssertEqual(draft.existingID, "free-space")
        XCTAssertEqual(draft.name, "Disk free space")
        XCTAssertEqual(draft.command, "Get-CimInstance ...")
        XCTAssertEqual(draft.cwd, "C:\\")
        XCTAssertEqual(draft.timeoutS, 60)
        XCTAssertTrue(draft.confirm)
    }

    func testCommandDraftNewDefaults() {
        let draft = CommandDraft()
        XCTAssertNil(draft.existingID)
        XCTAssertEqual(draft.name, "")
        XCTAssertEqual(draft.command, "")
        XCTAssertEqual(draft.cwd, "")
        XCTAssertEqual(draft.timeoutS, 30)
        XCTAssertTrue(draft.confirm)
    }

    // MARK: Event decoding

    func testMapBridgeEventBattery() {
        let event = SSEEvent(
            event: "battery",
            data: "{\"percent\": 19.0, \"charging\": false, \"on_ac\": false, \"why\": \"low_battery\"}")
        guard case .battery(let battery) = BridgeClient.mapBridgeEvent(event) else {
            return XCTFail("expected .battery")
        }
        XCTAssertEqual(battery.percent, 19)
        XCTAssertEqual(battery.why, "low_battery")
        XCTAssertEqual(battery.onAc, false)
    }

    func testMapBridgeEventScheduleRun() {
        let event = SSEEvent(
            event: "schedule_run",
            data: "{\"id\": \"abc\", \"command_id\": \"free-space\", \"command_name\": \"Disk free space\", \"ok\": true, \"exit_code\": 0, \"seconds\": 0.4}")
        guard case .scheduleRun(let run) = BridgeClient.mapBridgeEvent(event) else {
            return XCTFail("expected .scheduleRun")
        }
        XCTAssertEqual(run.commandId, "free-space")
        XCTAssertTrue(run.ok)
        XCTAssertEqual(run.exitCode, 0)
    }

    func testMapBridgeEventSnapshot() {
        let event = SSEEvent(
            event: "snapshot",
            data: "{\"services\": [{\"id\": \"basalt\", \"name\": \"Basalt\", \"running\": true, \"pid\": 123}], \"battery\": null}")
        guard case .snapshot(let snapshot) = BridgeClient.mapBridgeEvent(event) else {
            return XCTFail("expected .snapshot")
        }
        XCTAssertEqual(snapshot.services.count, 1)
        XCTAssertEqual(snapshot.services.first?.id, "basalt")
        XCTAssertNil(snapshot.battery)
    }

    func testMapBridgeEventUnknownIgnored() {
        let event = SSEEvent(event: "something_new", data: "{}")
        XCTAssertNil(BridgeClient.mapBridgeEvent(event))
    }

    // MARK: QR

    func testQRCodeGenerates() {
        let image = QRCode.image(
            for: "nexai://pair?name=L&port=8443&token=***&hosts=h")
        XCTAssertNotNil(image)
        // A QR code is square; a non-nil square image proves the
        // CIQRCodeGenerator path works on this SDK.
        if let image {
            XCTAssertEqual(image.size.width, image.size.height,
                           accuracy: 0.5)
        }
    }
}
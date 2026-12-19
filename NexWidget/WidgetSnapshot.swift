import Foundation
import WidgetKit

// MARK: - WidgetSnapshot (M21 phase 3 item 9)

/// The home-screen widget cannot reach the bridge itself, and iOS
/// gives the app only a few seconds in the background — so the app
/// writes a small snapshot (model state, latest speed, RAM, battery)
/// to the shared App Group container whenever it goes to the
/// background, and the widget renders whatever it finds there. A
/// snapshot older than 45 minutes is shown as stale.
enum WidgetSnapshot {
    static let suiteName = "group.com.diam0ndnex.nexaihub"
    static let key = "widget.snapshot"

    /// Local copy of the app's BridgeJSON settings: this file is
    /// compiled into the widget target too, which does not have
    /// BridgeJSON.
    private enum SnapshotJSON {
        static let decoder: JSONDecoder = {
            let d = JSONDecoder()
            d.keyDecodingStrategy = .convertFromSnakeCase
            return d
        }()
        static let encoder: JSONEncoder = {
            let e = JSONEncoder()
            e.keyEncodingStrategy = .convertToSnakeCase
            return e
        }()
    }

    struct Data: Codable {
        /// 0 = never synced.
        var t: Double
        /// "ready" / "loading" / "starting" / "stopped" / "crashed".
        var modelState: String?
        var modelName: String?
        var genTps: Double?
        var ramAvailableMb: Double?
        var batteryPercent: Double?
        var onAc: Bool?
    }

    static func write(modelState: String?, modelName: String?,
                      genTps: Double?, ramAvailableMb: Double?,
                      batteryPercent: Double?, onAc: Bool?) {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return }
        let snapshot = Data(t: Date().timeIntervalSince1970,
                            modelState: modelState,
                            modelName: modelName,
                            genTps: genTps,
                            ramAvailableMb: ramAvailableMb,
                            batteryPercent: batteryPercent,
                            onAc: onAc)
        if let data = try? SnapshotJSON.encoder.encode(snapshot) {
            defaults.set(data, forKey: key)
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func read() -> Data? {
        guard let defaults = UserDefaults(suiteName: suiteName),
              let data = defaults.data(forKey: key) else { return nil }
        return try? SnapshotJSON.decoder.decode(Data.self, from: data)
    }

    /// Older than this = stale (the widget says so and asks the owner
    /// to open the app once).
    static let staleAfterS: Double = 2700
}
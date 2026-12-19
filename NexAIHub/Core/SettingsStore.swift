import Foundation
import Combine
import SwiftUI

// MARK: - Settings enums

enum ThemePreference: String, Codable, CaseIterable, Identifiable {
    case system, dark, light
    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }

    /// nil = follow the system (DESIGN.md: dark is the default theme).
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}

enum ChatTextSize: String, Codable, CaseIterable, Identifiable {
    case small, medium, large, xLarge
    var id: String { rawValue }

    var label: String {
        switch self {
        case .small: "S"
        case .medium: "M"
        case .large: "L"
        case .xLarge: "XL"
        }
    }

    /// Message body font size for the default (.medium) case.
    var bodyFontSize: CGFloat {
        switch self {
        case .small: 14
        case .medium: 16
        case .large: 18
        case .xLarge: 21
        }
    }
}

enum AccentPreset: String, Codable, CaseIterable, Identifiable {
    case cyan, violet, indigo
    var id: String { rawValue }

    var label: String {
        switch self {
        case .cyan: "Cyan"
        case .violet: "Violet"
        case .indigo: "Indigo"
        }
    }

    /// DESIGN.md accent stops: cyan #00D9FF, violet #9E59FF, AccentColor #7C6BFF.
    var color: Color {
        switch self {
        case .cyan: Color(red: 0, green: 0.851, blue: 1)
        case .violet: Color(red: 0.62, green: 0.349, blue: 1)
        case .indigo: Color(red: 0.486, green: 0.42, blue: 1)
        }
    }
}

// MARK: - SettingsStore

/// UserDefaults-backed @Published settings. Token lives in Keychain, NOT here.
@MainActor
final class SettingsStore: ObservableObject {
    private enum Keys {
        static let theme = "settings.themePreference"
        static let haptics = "settings.hapticsEnabled"
        static let chatTextSize = "settings.chatTextSize"
        static let codeFontSize = "settings.codeFontSize"
        static let sendWithReturn = "settings.sendWithReturn"
        static let accent = "settings.accent"
        // M20: which laptop events fire a notification.
        static let alertsServiceState = "settings.alertsServiceState"
        static let alertsBattery = "settings.alertsBattery"
        static let alertsSchedules = "settings.alertsSchedules"
        // M21 phase 3: watchdog restarts + low-RAM alerts.
        static let alertsWatchdog = "settings.alertsWatchdog"
    }

    private let defaults: UserDefaults

    @Published var themePreference: ThemePreference {
        didSet { defaults.set(themePreference.rawValue, forKey: Keys.theme) }
    }
    @Published var hapticsEnabled: Bool {
        didSet {
            defaults.set(hapticsEnabled, forKey: Keys.haptics)
            Haptics.isEnabled = hapticsEnabled
        }
    }
    @Published var chatTextSize: ChatTextSize {
        didSet { defaults.set(chatTextSize.rawValue, forKey: Keys.chatTextSize) }
    }
    @Published var codeFontSize: Double {
        didSet { defaults.set(codeFontSize, forKey: Keys.codeFontSize) }
    }
    @Published var sendWithReturn: Bool {
        didSet { defaults.set(sendWithReturn, forKey: Keys.sendWithReturn) }
    }

    @Published var accentPreset: AccentPreset {
        didSet { defaults.set(accentPreset.rawValue, forKey: Keys.accent) }
    }

    /// M20: laptop event alerts (Settings > Alerts). All on by default.
    @Published var alertsServiceState: Bool {
        didSet { defaults.set(alertsServiceState, forKey: Keys.alertsServiceState) }
    }
    @Published var alertsBattery: Bool {
        didSet { defaults.set(alertsBattery, forKey: Keys.alertsBattery) }
    }
    @Published var alertsSchedules: Bool {
        didSet { defaults.set(alertsSchedules, forKey: Keys.alertsSchedules) }
    }
    /// M21 phase 3: watchdog auto-restarts and low-RAM alerts.
    @Published var alertsWatchdog: Bool {
        didSet { defaults.set(alertsWatchdog, forKey: Keys.alertsWatchdog) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        themePreference = ThemePreference(rawValue: defaults.string(forKey: Keys.theme) ?? "") ?? .dark
        hapticsEnabled = defaults.object(forKey: Keys.haptics) as? Bool ?? true
        chatTextSize = ChatTextSize(rawValue: defaults.string(forKey: Keys.chatTextSize) ?? "") ?? .medium
        codeFontSize = defaults.object(forKey: Keys.codeFontSize) as? Double ?? 13
        sendWithReturn = defaults.object(forKey: Keys.sendWithReturn) as? Bool ?? false
        accentPreset = AccentPreset(rawValue: defaults.string(forKey: Keys.accent) ?? "") ?? .cyan
        alertsServiceState = defaults.object(forKey: Keys.alertsServiceState) as? Bool ?? true
        alertsBattery = defaults.object(forKey: Keys.alertsBattery) as? Bool ?? true
        alertsSchedules = defaults.object(forKey: Keys.alertsSchedules) as? Bool ?? true
        alertsWatchdog = defaults.object(forKey: Keys.alertsWatchdog) as? Bool ?? true
        Haptics.isEnabled = hapticsEnabled
    }
}
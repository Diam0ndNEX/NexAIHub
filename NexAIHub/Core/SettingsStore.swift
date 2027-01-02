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
    case ember, ice, moss, iris
    var id: String { rawValue }

    var label: String {
        switch self {
        case .ember: "Ember"
        case .ice: "Ice"
        case .moss: "Moss"
        case .iris: "Iris"
        }
    }

    /// Bright on dark stone, deeper on light stone, so text stays readable.
    var color: Color {
        switch self {
        case .ember: Color(dark: 0xFF7A3D, light: 0xC2410C)
        case .ice: Color(dark: 0x5CC8FF, light: 0x0369A1)
        case .moss: Color(dark: 0x8FD46A, light: 0x3F7A1E)
        case .iris: Color(dark: 0xA99BFF, light: 0x5B45D6)
        }
    }
}

enum HomeCard: String, CaseIterable, Identifiable {
    case tools, problems, terminals, pinned, recent
    var id: String { rawValue }
    var title: String {
        switch self {
        case .tools: "Tools"
        case .problems: "Needs a look"
        case .terminals: "Terminals"
        case .pinned: "Pinned commands"
        case .recent: "Recently"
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
        static let alertsTerminal = "settings.alertsTerminal"
        static let homeCards = "settings.homeCards"
        static let pinnedCommands = "settings.pinnedCommands"
        static let appLock = "settings.appLock"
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
        didSet {
            defaults.set(accentPreset.rawValue, forKey: Keys.accent)
            Theme.accent = accentPreset.color
        }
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

    /// 5.1: a long command in a terminal is done.
    @Published var alertsTerminal: Bool {
        didSet { defaults.set(alertsTerminal, forKey: Keys.alertsTerminal) }
    }

    /// The cards on Home, in the owner's order; hidden ones are left out.
    @Published var homeCards: [HomeCard] {
        didSet { defaults.set(homeCards.map(\.rawValue), forKey: Keys.homeCards) }
    }

    /// Saved commands shown on Home.
    @Published var pinnedCommands: [String] {
        didSet { defaults.set(pinnedCommands, forKey: Keys.pinnedCommands) }
    }
    /// Face ID before the app shows anything.
    @Published var appLock: Bool {
        didSet { defaults.set(appLock, forKey: Keys.appLock) }
    }

    func togglePin(_ commandID: String) {
        if let index = pinnedCommands.firstIndex(of: commandID) {
            pinnedCommands.remove(at: index)
        } else {
            pinnedCommands.append(commandID)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        themePreference = ThemePreference(rawValue: defaults.string(forKey: Keys.theme) ?? "") ?? .dark
        hapticsEnabled = defaults.object(forKey: Keys.haptics) as? Bool ?? true
        chatTextSize = ChatTextSize(rawValue: defaults.string(forKey: Keys.chatTextSize) ?? "") ?? .medium
        codeFontSize = defaults.object(forKey: Keys.codeFontSize) as? Double ?? 13
        sendWithReturn = defaults.object(forKey: Keys.sendWithReturn) as? Bool ?? false
        accentPreset = AccentPreset(rawValue: defaults.string(forKey: Keys.accent) ?? "") ?? .ember
        var cards = defaults.stringArray(forKey: Keys.homeCards)?.compactMap(HomeCard.init(rawValue:)) ?? HomeCard.allCases
        // New in 5.3: shown once to those who arranged their cards before.
        if !defaults.bool(forKey: "settings.homeCards.tools") {
            defaults.set(true, forKey: "settings.homeCards.tools")
            if !cards.contains(.tools) {
                cards.insert(.tools, at: 0)
                defaults.set(cards.map(\.rawValue), forKey: Keys.homeCards)
            }
        }
        homeCards = cards
        pinnedCommands = defaults.stringArray(forKey: Keys.pinnedCommands) ?? []
        appLock = defaults.bool(forKey: Keys.appLock)
        alertsServiceState = defaults.object(forKey: Keys.alertsServiceState) as? Bool ?? true
        alertsBattery = defaults.object(forKey: Keys.alertsBattery) as? Bool ?? true
        alertsSchedules = defaults.object(forKey: Keys.alertsSchedules) as? Bool ?? true
        alertsTerminal = defaults.object(forKey: Keys.alertsTerminal) as? Bool ?? true
        alertsWatchdog = defaults.object(forKey: Keys.alertsWatchdog) as? Bool ?? true
        Haptics.isEnabled = hapticsEnabled
        Theme.accent = accentPreset.color
    }
}
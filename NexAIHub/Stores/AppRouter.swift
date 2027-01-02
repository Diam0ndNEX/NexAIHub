import Foundation
import Combine

enum AppTab: String, CaseIterable, Identifiable {
    case home, control, monitor, run, chat
    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: "Home"
        case .control: "Control"
        case .monitor: "Monitor"
        case .run: "Run"
        case .chat: "Chat"
        }
    }

    var systemImage: String {
        switch self {
        case .home: "circle.hexagongrid"
        case .control: "switch.2"
        case .monitor: "waveform.path.ecg"
        case .run: "terminal"
        case .chat: "bubble.left.and.text.bubble.right"
        }
    }
}

enum SettingsPage: String, Hashable, CaseIterable, Identifiable {
    case connections, look, alerts, watchdog, security, backup, update, chat, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .connections: "Connection"
        case .look: "Look and feel"
        case .alerts: "Alerts"
        case .watchdog: "Watchdog"
        case .security: "Security"
        case .backup: "Backup"
        case .update: "Updates"
        case .chat: "Chat"
        case .about: "About and logs"
        }
    }

    var systemImage: String {
        switch self {
        case .connections: "laptopcomputer.and.iphone"
        case .look: "paintpalette"
        case .alerts: "bell"
        case .watchdog: "stethoscope"
        case .security: "lock.shield"
        case .backup: "externaldrive"
        case .update: "arrow.down.circle"
        case .chat: "text.bubble"
        case .about: "info.circle"
        }
    }
}

/// Navigation state of one window.
@MainActor
final class AppRouter: ObservableObject {
    @Published var tab: AppTab = .home
    @Published var showSettings = false
    @Published var settingsPath: [SettingsPage] = []
    @Published var showPalette = false
    /// A service whose page Control should open.
    @Published var openServiceID: String?
    @Published var showSpeedTest = false
    @Published var showProcesses = false
    @Published var showCheckup = false
    @Published var showLaptopFiles = false
    @Published var showScreen = false
    @Published var showProjects = false
    @Published var showKeeps = false
    /// A chat that the chat tab should open.
    @Published var openChat: UUID?
    /// The page to open of "Inside the laptop".
    @Published var inside: InsideStart?
    @Published var showAutomations = false
    @Published var showLogSearch = false
    /// Text for the terminal's input line.
    @Published var terminalDraft: String?

    func openSettings(_ page: SettingsPage? = nil) {
        settingsPath = page.map { [$0] } ?? []
        showSettings = true
    }

    func openService(_ id: String) {
        tab = .control
        openServiceID = id
    }
}

/// Which page of "Inside the laptop" opens first; nil is the list.
struct InsideStart: Identifiable {
    let id = UUID()
    var page: InsidePage?
}

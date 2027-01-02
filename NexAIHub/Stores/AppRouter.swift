import Foundation
import Combine

enum AppTab: String, CaseIterable, Identifiable {
    case now, chat, model, laptop, search
    var id: String { rawValue }

    var title: String {
        switch self {
        case .now: "Now"
        case .chat: "Chat"
        case .model: "Model"
        case .laptop: "Laptop"
        case .search: "Search"
        }
    }

    var systemImage: String {
        switch self {
        case .now: "waveform.path.ecg"
        case .chat: "bubble.left"
        case .model: "cube"
        case .laptop: "laptopcomputer"
        case .search: "magnifyingglass"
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
    @Published var tab: AppTab = .now
    /// What is open in the Laptop tab.
    @Published var laptopPath: [LaptopPage] = []
    @Published var showSettings = false
    @Published var settingsPath: [SettingsPage] = []
    @Published var showPalette = false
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
        tab = .laptop
        laptopPath = [.services, .service(id)]
    }

    /// The terminals; `draft` is text for the input line.
    func openTerminal(_ draft: String = "") {
        tab = .laptop
        laptopPath = [.run]
        terminalDraft = draft
    }
}

/// Which page of "Inside the laptop" opens first; nil is the list.
struct InsideStart: Identifiable {
    let id = UUID()
    var page: InsidePage?
}

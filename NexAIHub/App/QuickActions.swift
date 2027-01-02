import SwiftUI
import UIKit

/// The menu when one holds the app's icon on the Home Screen. The entries are
/// in project.yml (UIApplicationShortcutItems).
@MainActor
final class QuickActions: ObservableObject {
    static let shared = QuickActions()
    @Published var pending: String?
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { QuickActions.shared.pending = item.type }
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        QuickActions.shared.pending = shortcutItem.type
        completionHandler(true)
    }
}

/// Carries out what was chosen there, or by a Shortcut.
struct QuickActionHandler: ViewModifier {
    @ObservedObject private var actions = QuickActions.shared
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var terminal: TerminalStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster

    func body(content: Content) -> some View {
        content.onChange(of: actions.pending, initial: true) { _, action in
            guard let action else { return }
            actions.pending = nil
            Task { await run(action) }
        }
    }
    private func run(_ action: String) async {
        // Right after the start the line to the laptop may still be coming up.
        for _ in 0..<20 where !connection.linkState.isConnected { try? await Task.sleep(nanoseconds: 300_000_000) }
        switch action {
        case "terminal":
            router.openTerminal()
            guard await terminal.unlock() else { return }
            do { try await terminal.open() } catch { toaster.show(error) }
        case "start":
            router.tab = .now
            do { try await laptop.run("start") } catch { toaster.show(error) }
        case "chat":
            router.tab = .chat
            AskNexRequestStore.shared.submit(prompt: "", sendNow: false)
        // The entry of the Home Screen menu has kept its old name.
        case "monitor":
            router.tab = .laptop
            router.laptopPath = [.monitor]
        default: router.tab = AppTab(rawValue: action) ?? .now
        }
    }
}

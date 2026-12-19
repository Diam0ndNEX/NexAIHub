import Foundation
import Combine

// MARK: - AppRouter

/// Cross-tab navigation state. MainTabView binds its TabView selection
/// to `tab`; other tabs (and the Ask Nex intent) switch it.
@MainActor
final class AppRouter: ObservableObject {
    @Published var tab: AppTab = .services
}
import Foundation
import Combine

// MARK: - AppRouter

/// Cross-tab navigation state (M7). The Files tab can send the user to a
/// chat in the Chats tab ("Ask about this file"). MainTabView binds its
/// TabView selection to `tab`; ChatsView watches `openConversationRequest`
/// and opens + clears it.
@MainActor
final class AppRouter: ObservableObject {
    @Published var tab: AppTab = .chats
    
    /// One-shot request: set by another tab, consumed by ChatsView.
    @Published var openConversationRequest: UUID?
}
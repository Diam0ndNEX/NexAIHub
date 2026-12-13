import SwiftUI

// M0 placeholder. Replaced in M2 by the real app shell (see docs/ARCHITECTURE.md).
@main
struct NexAIHubApp: App {
    var body: some Scene {
        WindowGroup {
            ZStack {
                LinearGradient(colors: [Color(red: 0.05, green: 0.04, blue: 0.16),
                                        Color(red: 0.10, green: 0.03, blue: 0.22)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 48, weight: .semibold))
                        .foregroundStyle(.cyan, .purple)
                    Text("Nex AI Hub")
                        .font(.largeTitle.bold())
                        .foregroundStyle(.white)
                    Text("Pipeline OK")
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .preferredColorScheme(.dark)
        }
    }
}

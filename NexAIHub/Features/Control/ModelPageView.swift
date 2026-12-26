import SwiftUI
import WebKit

/// Opens Basalt's own web page inside the app.
struct ModelPageButton: View {
    @EnvironmentObject private var connection: ConnectionManager
    @State private var page: Target?
    @State private var working = false
    @State private var error: String?

    private struct Target: Identifiable {
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Button { open() } label: {
                if working { ProgressView() } else { Text("Open Basalt's page") }
            }
            .buttonStyle(.nexSecondary)
            .disabled(working)
            if let error {
                Notice(level: "bad", text: error)
            }
        }
        .fullScreenCover(item: $page) { ModelPageScreen(url: $0.url) }
    }

    private func open() {
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                let answer = try await connection.call { try await $0.modelPage() }
                if let url = URL(string: answer.url) { page = Target(url: url) }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ModelPageScreen: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    EmptyStateView(systemImage: "wifi.slash", title: "Can't open it",
                                   message: "\(failure) Is Tailscale on on this device?")
                } else {
                    Web(url: url, failure: $failure)
                        .id(attempt)
                        .ignoresSafeArea(edges: .bottom)
                }
            }
            .navigationTitle("Basalt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        failure = nil
                        attempt += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Reload")
                }
            }
        }
    }

    private struct Web: UIViewRepresentable {
        let url: URL
        @Binding var failure: String?

        func makeCoordinator() -> Coordinator { Coordinator(failure: $failure) }

        func makeUIView(context: Context) -> WKWebView {
            let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            view.navigationDelegate = context.coordinator
            view.load(URLRequest(url: url, timeoutInterval: 15))
            return view
        }

        func updateUIView(_ view: WKWebView, context: Context) {}

        final class Coordinator: NSObject, WKNavigationDelegate {
            @Binding var failure: String?

            init(failure: Binding<String?>) { _failure = failure }

            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                         withError error: Error) {
                failure = error.localizedDescription
            }
        }
    }
}

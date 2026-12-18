import SwiftUI

// MARK: - QuickOpenView

/// Quick open sheet (M16 A4, ⌘P): searches the selected root through
/// /v1/files/search and opens the chosen file in the code editor.
/// Debounced via `.task(id: query)` - every keystroke cancels the
/// pending search task, so only the last one runs.
struct QuickOpenView: View {
    @EnvironmentObject private var fileStore: FileStore
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var results: [FileSearchHit] = []
    @State private var isSearching = false

    var body: some View {
        NavigationStack {
            Group {
                if isSearching && results.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if results.isEmpty {
                    emptyState
                } else {
                    resultList
                }
            }
            .navigationTitle("Quick open")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: query) {
            // Debounce: a new keystroke cancels the pending search.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            isSearching = true
            let hits = await fileStore.searchFiles(query)
            guard !Task.isCancelled else { return }
            results = hits
            isSearching = false
        }
    }

    private var emptyState: some View {
        ContentUnavailableView(
            "No files found",
            systemImage: "magnifyingglass",
            description: Text("Type to search the selected root."))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var resultList: some View {
        List(results) { hit in
            Button {
                Haptics.tap()
                fileStore.openSearchHit(hit)
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(hit.name)
                        .font(.body)
                    Text(hit.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityLabel(hit.path)
        }
    }
}
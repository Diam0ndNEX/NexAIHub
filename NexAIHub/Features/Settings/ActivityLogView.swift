import SwiftUI
import UIKit

/// M18: the activity log sheet — everything the app did, newest last, with
/// a share button that hands the whole log to the share sheet, plus copy
/// and clear. Reached from Settings > Diagnostics.
struct ActivityLogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []

    var body: some View {
        NavigationStack {
            Group {
                if lines.isEmpty {
                    EmptyStateView(systemImage: "doc.text",
                                   title: "Nothing logged yet",
                                   message: "Do something in the app — every request, reply and error lands here.")
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                    Text(line)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(line.contains("[err]")
                                            ? Theme.accent
                                            : Color.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(index)
                                }
                            }
                            .padding(8)
                        }
                        .refreshable { reload() }
                        .onAppear {
                            if let last = lines.indices.last {
                                proxy.scrollTo(last, anchor: .bottom)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Activity log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    ShareLink(item: lines.joined(separator: "\n"),
                              preview: SharePreview("Nex AI activity log",
                                                    image: Image(systemName: "doc.text"))) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Button {
                        UIPasteboard.general.string = lines.joined(separator: "\n")
                        Haptics.success()
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    Button(role: .destructive) {
                        ActivityLog.shared.clear()
                        lines = []
                        Haptics.success()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
            .onAppear { reload() }
        }
    }

    private func reload() {
        lines = ActivityLog.shared.recent(500)
    }
}
import SwiftUI

// MARK: - ChangelogView

/// Settings > What's new: the repo CHANGELOG.md rendered in the app.
/// The same file is bundled into the app, so the in-app changelog and
/// the repo file can never drift apart. Also used for the one-shot
/// "new version" sheet after an update (single-entry list).
struct ChangelogView: View {
    let entries: [ChangelogEntry]
    var title: String = "What's new"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if entries.isEmpty {
                Text("No changelog bundled with this build.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                Section {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        ForEach(entry.lines, id: \.self) { line in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•")
                                    .foregroundStyle(Theme.accent)
                                Text(line)
                                    .font(.subheadline)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    HStack {
                        Text(entry.version)
                            .font(.body.weight(.semibold))
                        Spacer()
                        Text(entry.date)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}
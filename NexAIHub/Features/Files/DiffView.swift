import SwiftUI

// MARK: - DiffLinesView (M16 A2)

/// Line-level diff rendering: the same gutter + monospaced rows as
/// CodeLinesView, plus per-row backgrounds - green for added lines,
/// red for removed ones - and old/new line numbers in the gutter.
struct DiffLinesView: View {
    let lines: [DiffLine]
    var language: String?
    var fontSize: CGFloat = 13

    private var cardBackground: Color { Color(hex: 0x171226) }

    private var gutterWidth: CGFloat {
        let maxNumber = Swift.max(lines.count,
                                  lines.flatMap { [$0.oldNumber, $0.newNumber] }
                                      .compactMap { $0 }.max() ?? 1)
        let digits = String(maxNumber).count
        let charWidth = fontSize * 0.62
        return CGFloat(digits) * charWidth + 34
    }

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    row(line)
                }
            }
            .padding(.vertical, Spacing.sm)
        }
        .background(cardBackground)
    }

    private func row(_ line: DiffLine) -> some View {
        HStack(alignment: .top, spacing: 0) {
            // Gutter: marker + old/new line numbers.
            Text(gutterText(line))
                .font(Type.code(size: fontSize))
                .foregroundStyle(gutterColor(line))
                .lineLimit(1)
                .frame(minWidth: gutterWidth, alignment: .trailing)
                .padding(.leading, Spacing.sm)
                .background(Color.white.opacity(0.03))
            // Content.
            Text(line.text.isEmpty ? " " : line.text)
                .font(Type.code(size: fontSize))
                .foregroundStyle(rowTextColor(line))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(rowBackground(line))
                .accessibilityElement(children: .combine)
        }
        .accessibilityElement(children: .combine)
    }

    private func gutterText(_ line: DiffLine) -> String {
        let marker: String
        switch line.kind {
        case .same: marker = " "
        case .added: marker = "+"
        case .removed: marker = "-"
        }
        let numbers = line.oldNumber != nil || line.newNumber != nil
            ? "\(line.oldNumber.map(String.init) ?? "")|\(line.newNumber.map(String.init) ?? "")"
            : ""
        return numbers.isEmpty ? marker : "\(marker) \(numbers)"
    }

    private func gutterColor(_ line: DiffLine) -> Color {
        switch line.kind {
        case .same: .white.opacity(0.28)
        case .added: Theme.success
        case .removed: Theme.danger
        }
    }

    private func rowTextColor(_ line: DiffLine) -> Color {
        line.kind == .same ? .white.opacity(0.92) : .white
    }

    private func rowBackground(_ line: DiffLine) -> Color {
        switch line.kind {
        case .same: .clear
        case .added: Theme.success.opacity(0.14)
        case .removed: Theme.danger.opacity(0.14)
        }
    }
}

// MARK: - FileDiffSheet

/// Full-screen sheet showing the line diff between two versions of a
/// file (disk vs the editing buffer), with a +/- summary header. Used
/// by the "Show changes" toolbar action and the 409 conflict prompt.
struct FileDiffSheet: View {
    let oldContent: String
    let newContent: String
    var language: String?
    var fontSize: CGFloat = 13

    @Environment(\.dismiss) private var dismiss

    private var diffLines: [DiffLine] {
        LineDiff.diff(old: oldContent, new: newContent)
    }

    var body: some View {
        NavigationStack {
            diffContent
                .background(AppBackground())
                .navigationTitle("Changes")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    summaryBar
                }
        }
    }

    @ViewBuilder
    private var diffContent: some View {
        if diffLines.allSatisfy({ $0.kind == .same }) {
            noChangesState
        } else {
            DiffLinesView(lines: diffLines,
                          language: language,
                          fontSize: fontSize)
        }
    }

    private var noChangesState: some View {
        VStack(spacing: Spacing.sm) {
            Image(systemName: "checkmark.circle")
                .font(.largeTitle)
                .foregroundStyle(Theme.success)
            Text("No changes")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var summary: LineDiff.Summary {
        LineDiff.summary(of: diffLines)
    }

    private var summaryBar: some View {
        HStack(spacing: Spacing.md) {
            Label("+\(summary.added)", systemImage: "plus.circle.fill")
                .foregroundStyle(Theme.success)
            Label("-\(summary.removed)", systemImage: "minus.circle.fill")
                .foregroundStyle(Theme.danger)
            Spacer()
            Text("old vs buffer")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .background(.ultraThinMaterial)
    }
}

// MARK: - GitDiffSheet

/// Full-screen sheet with the open file's diff against HEAD (M16 A3:
/// "a diff of the open file against the last commit"). `diffText` is
/// the unified `git diff` output from the bridge, parsed into rows by
/// LineDiff.parseUnifiedDiff.
struct GitDiffSheet: View {
    let path: String
    let diffText: String
    var language: String?
    var fontSize: CGFloat = 13

    @Environment(\.dismiss) private var dismiss

    private var diffLines: [DiffLine] {
        LineDiff.parseUnifiedDiff(diffText)
    }

    var body: some View {
        NavigationStack {
            diffContent
                .background(AppBackground())
                .navigationTitle("Diff vs HEAD")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    summaryBar
                }
        }
    }

    @ViewBuilder
    private var diffContent: some View {
        if diffLines.allSatisfy({ $0.kind == .same }) {
            noChangesState
        } else {
            DiffLinesView(lines: diffLines,
                          language: language,
                          fontSize: fontSize)
        }
    }

    private var noChangesState: some View {
        VStack(spacing: Spacing.sm) {
            Image(systemName: "checkmark.circle")
                .font(.largeTitle)
                .foregroundStyle(Theme.success)
            Text("No changes vs HEAD")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var summary: LineDiff.Summary {
        LineDiff.summary(of: diffLines)
    }

    private var summaryBar: some View {
        HStack(spacing: Spacing.md) {
            Label("+\(summary.added)", systemImage: "plus.circle.fill")
                .foregroundStyle(Theme.success)
            Label("-\(summary.removed)", systemImage: "minus.circle.fill")
                .foregroundStyle(Theme.danger)
            Spacer()
            Text(path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .background(.ultraThinMaterial)
    }
}
import SwiftUI

// The 6.0 building blocks: groups of rows, small buttons, the line of light.

/// What a row shows: icon, title, a second line, and a value on the right.
struct RowLabel: View {
    var icon: String?
    let title: String
    var detail = ""
    var value = ""
    var tint: Color = .primary
    var chevron = false

    var body: some View {
        HStack(spacing: Spacing.sm) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundStyle(tint == .primary ? Color.secondary : tint)
                    .frame(width: 22)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline).foregroundStyle(tint)
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: Spacing.xs)
            if !value.isEmpty {
                Text(value).font(.subheadline).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            if chevron {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .padding(.vertical, 7)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }
}

/// Rows on one surface, with hairlines between them.
struct RowGroup<Content: View>: View {
    var title = ""
    var note = ""
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if !title.isEmpty {
                Text(title).font(NexFont.heading).accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        row
                        if row.id != rows.last?.id { Divider().overlay(Theme.cardStroke).padding(.leading, 34) }
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
            if !note.isEmpty {
                Text(note).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The small grey button at the end of a row.
struct RowButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.primary)
            .lineLimit(1)
            .padding(.horizontal, 13)
            .frame(minHeight: 32)
            .background(Theme.raised, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
    }
}
extension ButtonStyle where Self == RowButtonStyle {
    static var nexRow: RowButtonStyle { RowButtonStyle() }
}

/// A choice among a few: icon over word; the chosen one is white.
struct ChoiceButton: View {
    let icon: String
    let title: String
    let chosen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 15, weight: .medium)).frame(height: 18)
                Text(title).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 54)
            .foregroundStyle(chosen ? Theme.onButton : Color.primary)
            .background(chosen ? Theme.button : Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Parts of a whole next to each other.
struct PartsBar: View {
    struct Part: Identifiable {
        var name: String
        var amount: Double
        var color: Color
        var id: String { name }
    }
    let parts: [Part]
    let total: Double
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 2) {
                ForEach(parts.filter { $0.amount > 0 }) { part in
                    Rectangle().fill(part.color).frame(width: max(2, geo.size.width * min(1, part.amount / max(total, 0.001)) - 2))
                }
                Rectangle().fill(Theme.raised)
            }
            .clipShape(Capsule())
        }
        .frame(height: height)
        .animation(Motion.standardSpring, value: parts.map(\.amount))
        .accessibilityElement()
        .accessibilityLabel(parts.map { "\($0.name) \(Int($0.amount.rounded()))" }.joined(separator: ", "))
    }
}

/// One line that shows how something went, brightest at its newest end.
struct LightLine: View {
    let values: [Double]
    var top: Double?
    var tint: Color = Theme.accent

    private func points(_ size: CGSize) -> [CGPoint] {
        guard values.count > 1 else { return [] }
        let high = max(top ?? 0, (values.max() ?? 1) * 1.1, 0.001)
        return values.enumerated().map { i, v in
            CGPoint(x: size.width * CGFloat(i) / CGFloat(values.count - 1), y: size.height * (1 - CGFloat(min(1, max(0, v / high))) * 0.9) - 2)
        }
    }

    var body: some View {
        Canvas { context, size in
            let all = points(size)
            guard let first = all.first, let last = all.last else { return }
            var line = Path()
            line.move(to: first)
            for (a, b) in zip(all, all.dropFirst()) {
                let middle = (a.x + b.x) / 2
                line.addCurve(to: b, control1: CGPoint(x: middle, y: a.y), control2: CGPoint(x: middle, y: b.y))
            }
            var area = line
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .linearGradient(Gradient(colors: [tint.opacity(0.32), tint.opacity(0)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            context.stroke(line, with: .linearGradient(Gradient(colors: [tint.opacity(0.35), tint, Theme.lineEnd]), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)),
                           style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            context.fill(Path(ellipseIn: CGRect(x: last.x - 9, y: last.y - 5, width: 10, height: 10)), with: .color(tint.opacity(0.35)))
            context.fill(Path(ellipseIn: CGRect(x: last.x - 7, y: last.y - 3, width: 6, height: 6)), with: .color(Theme.lineEnd))
        }
        .accessibilityHidden(true)
    }
}

/// The light behind a page: warm while the model works, cold while it is off.
struct Glow: View {
    enum Mood { case warm, cold, none }
    let mood: Mood

    var body: some View {
        GeometryReader { geo in
            if mood != .none {
                RadialGradient(colors: mood == .warm ? [Theme.accent.opacity(0.34), Theme.accent.opacity(0.1), .clear] : [Theme.blue.opacity(0.13), .clear],
                               center: UnitPoint(x: 0.78, y: 0.02), startRadius: 0, endRadius: max(geo.size.width, 440))
            }
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.8), value: mood)
        .allowsHitTesting(false)
    }
}

/// A number with its name below.
struct NumberCell: View {
    let value: String
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(NexFont.number).lineLimit(1).minimumScaleFactor(0.7)
            Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

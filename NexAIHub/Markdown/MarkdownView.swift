import SwiftUI

// MARK: - Parse cache (ARCHITECTURE.md section 6)

/// Caches `[MDBlock]` per message id + content so finished messages are
/// parsed once. Streaming messages re-parse only through `blocks(for:streaming:)`,
/// which rate-limits to ~10 parses/s. Main-actor only (used from views).
enum MarkdownCache {
    private struct Entry {
        var hash: Int
        var blocks: [MDBlock]
    }

    private static var cache: [UUID: Entry] = [:]
    private static var streamingTimestamps: [UUID: Date] = [:]
    private static let maxEntries = 300

    static func blocks(for id: UUID, content: String) -> [MDBlock] {
        let hash = content.hashValue
        if let entry = cache[id], entry.hash == hash { return entry.blocks }
        let blocks = MarkdownParser.parse(content)
        store(id: id, hash: hash, blocks: blocks)
        return blocks
    }

    /// Rate-limited parse for a message that is still streaming.
    static func blocks(for id: UUID, content: String, streaming: Bool) -> [MDBlock] {
        guard streaming else { return blocks(for: id, content: content) }
        let hash = content.hashValue
        let now = Date()
        if let entry = cache[id], entry.hash == hash { return entry.blocks }
        if let last = streamingTimestamps[id], now.timeIntervalSince(last) < 0.1 {
            // Re-parse later, but render the previous parse until then.
            return cache[id]?.blocks ?? MarkdownParser.parse(content)
        }
        streamingTimestamps[id] = now
        let blocks = MarkdownParser.parse(content)
        store(id: id, hash: hash, blocks: blocks)
        return blocks
    }

    static func clear(id: UUID) {
        cache[id] = nil
        streamingTimestamps[id] = nil
    }

    static func clearAll() {
        cache.removeAll()
        streamingTimestamps.removeAll()
    }

    private static func store(id: UUID, hash: Int, blocks: [MDBlock]) {
        if cache.count >= maxEntries, let oldest = cache.keys.first {
            cache[oldest] = nil
        }
        cache[id] = Entry(hash: hash, blocks: blocks)
    }
}

// MARK: - Inline rendering (AttributedString runs)

/// Converts `[MDInline]` spans into one AttributedString. Runs keep fonts,
/// colors, bold/italic intents and links; `Text(AttributedString)` renders
/// them and makes links tappable via the openURL environment.
enum MDInlineRenderer {

    static func attributed(_ spans: [MDInline], fontSize: CGFloat,
                           baseColor: Color = .primary,
                           linkColor: Color = Theme.accentCyan,
                           codeBackground: Color = Color.white.opacity(0.08)) -> AttributedString {
        var result = AttributedString()
        for span in spans {
            result.append(inline(span, inheritsBold: false, inheritsItalic: false,
                                 fontSize: fontSize, baseColor: baseColor,
                                 linkColor: linkColor, codeBackground: codeBackground))
        }
        return result
    }

    private static func inline(_ span: MDInline, inheritsBold: Bool, inheritsItalic: Bool,
                               fontSize: CGFloat, baseColor: Color, linkColor: Color,
                               codeBackground: Color) -> AttributedString {
        switch span {
        case .text(let string):
            var run = AttributedString(string)
            run.foregroundColor = baseColor
            applyIntents(&run, bold: inheritsBold, italic: inheritsItalic)
            return run

        case .bold(let nested):
            var result = AttributedString()
            for child in nested {
                result.append(inline(child, inheritsBold: true, inheritsItalic: inheritsItalic,
                                     fontSize: fontSize, baseColor: baseColor,
                                     linkColor: linkColor, codeBackground: codeBackground))
            }
            return result

        case .italic(let nested):
            var result = AttributedString()
            for child in nested {
                result.append(inline(child, inheritsBold: inheritsBold, inheritsItalic: true,
                                     fontSize: fontSize, baseColor: baseColor,
                                     linkColor: linkColor, codeBackground: codeBackground))
            }
            return result

        case .code(let string):
            var run = AttributedString(string)
            run.font = .system(size: fontSize - 1, design: .monospaced)
            run.foregroundColor = Theme.accentCyan
            run.backgroundColor = codeBackground
            applyIntents(&run, bold: inheritsBold, italic: inheritsItalic)
            return run

        case .link(let nested, let url):
            var result = AttributedString()
            for child in nested {
                var run = inline(child, inheritsBold: inheritsBold, inheritsItalic: inheritsItalic,
                                 fontSize: fontSize, baseColor: baseColor,
                                 linkColor: linkColor, codeBackground: codeBackground)
                run.link = URL(string: url)
                run.foregroundColor = linkColor
                result.append(run)
            }
            return result
        }
    }

    private static func applyIntents(_ run: inout AttributedString, bold: Bool, italic: Bool) {
        var intents = run.inlinePresentationIntent ?? []
        if bold { intents.insert(.stronglyEmphasized) }
        if italic { intents.insert(.emphasized) }
        run.inlinePresentationIntent = intents
    }
}

// MARK: - MarkdownView

/// Renders parsed markdown blocks (ARCHITECTURE.md `MarkdownView.swift`).
/// Code blocks delegate to `CodeBlockView`; everything else is pure SwiftUI.
struct MarkdownView: View {
    let blocks: [MDBlock]
    /// True while the message is still streaming: code renders unhighlighted
    /// and the parse is rate-limited by the caller (MarkdownCache).
    var streaming = false
    var bodyFontSize: CGFloat = 16
    var codeFontSize: CGFloat = 13

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: MDBlock) -> some View {
        switch block {
        case .heading(let level, let inline):
            headingView(level: level, spans: inline)
        case .paragraph(let inline):
            Text(MDInlineRenderer.attributed(inline, fontSize: bodyFontSize))
                .font(.system(size: bodyFontSize))
                .textSelection(.enabled)
        case .list(let ordered, let items):
            listView(ordered: ordered, items: items)
        case .quote(let inner):
            quoteView(inner)
        case .table(let header, let rows, let aligns):
            tableView(header: header, rows: rows, aligns: aligns)
        case .rule:
            Divider().overlay(Color.white.opacity(0.12))
        case .code(let language, let code):
            CodeBlockView(language: language, code: code,
                          highlighted: !streaming, codeFontSize: codeFontSize)
        }
    }

    @ViewBuilder
    private func headingView(level: Int, spans: [MDInline]) -> some View {
        Text(MDInlineRenderer.attributed(spans, fontSize: headingFontSize(level)))
            .font(.system(size: headingFontSize(level), weight: .bold))
            .padding(.top, level <= 2 ? Spacing.xxs : 0)
    }

    private func headingFontSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: bodyFontSize + 8
        case 2: bodyFontSize + 5
        case 3: bodyFontSize + 3
        default: bodyFontSize + 1
        }
    }

    @ViewBuilder
    private func listView(ordered: Bool, items: [MDListItem]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .top, spacing: Spacing.xs) {
                    Text(ordered ? "\(index + 1)." : "\u{2022}")
                        .font(.system(size: bodyFontSize))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 18, alignment: .trailing)
                    Text(MDInlineRenderer.attributed(item.inline, fontSize: bodyFontSize))
                        .font(.system(size: bodyFontSize))
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .padding(.leading, CGFloat(item.indent) * 18)
            }
        }
    }

    @ViewBuilder
    private func quoteView(_ blocks: [MDBlock]) -> some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Theme.accent.opacity(0.6))
                .frame(width: 3)
                .padding(.vertical, 2)
            MarkdownView(blocks: blocks, streaming: streaming,
                         bodyFontSize: bodyFontSize, codeFontSize: codeFontSize)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func tableView(header: [MDInline], rows: [[MDInline]],
                           aligns: [MDTableAlign]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(spacing: 0) {
                tableRow(spans: header, aligns: aligns, isHeader: true, zebra: false)
                    .overlay(Rectangle().frame(height: 1).foregroundStyle(.quaternary),
                             alignment: .bottom)
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    tableRow(spans: row, aligns: aligns, isHeader: false,
                             zebra: index % 2 == 1)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: Radii.chip, style: .continuous)
                .fill(Color.white.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radii.chip, style: .continuous)
                .strokeBorder(Theme.cardStroke, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func tableRow(spans: [MDInline], aligns: [MDTableAlign],
                          isHeader: Bool, zebra: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(spans.enumerated()), id: \.offset) { index, span in
                let align = index < aligns.count ? aligns[index] : .left
                Text(MDInlineRenderer.attributed([span], fontSize: bodyFontSize - 1))
                    .font(.system(size: bodyFontSize - 1,
                                  weight: isHeader ? .semibold : .regular))
                    .frame(maxWidth: .infinity, alignment: horizontalAlignment(align))
                    .padding(.horizontal, Spacing.xs)
                    .padding(.vertical, Spacing.xs)
            }
        }
        .background(zebra ? Color.white.opacity(0.04) : Color.clear)
    }

    private func horizontalAlignment(_ align: MDTableAlign) -> Alignment {
        switch align {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        }
    }
}
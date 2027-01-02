import Charts
import SwiftUI

/// How long the laptop was on each day, what it used and how hot it got.
struct DaysPage: View {
    enum Measure: String, CaseIterable, Identifiable {
        case hours = "Hours on", energy = "Energy", cost = "Cost", heat = "Hottest", tokens = "Model", data = "Internet"
        var id: String { rawValue }

        var icon: String {
            switch self {
            case .hours: "clock"
            case .energy: "bolt"
            case .cost: "eurosign"
            case .heat: "thermometer.medium"
            case .tokens: "text.bubble"
            case .data: "arrow.up.arrow.down"
            }
        }
        var tint: Color {
            switch self {
            case .hours: Theme.blue
            case .energy: Theme.amber
            case .cost: Theme.success
            case .heat: Theme.danger
            case .tokens: Theme.accent
            case .data: Theme.teal
            }
        }

        func value(_ day: UsageDay, cents: Double) -> Double {
            switch self {
            case .hours: (day.onS ?? 0) / 3600
            case .energy: day.wattHours / 1000
            case .cost: day.wattHours / 1000 * cents / 100
            case .heat: day.maxTempC ?? 0
            case .tokens: Double(day.outputTokens)
            case .data: ((day.downBytes ?? 0) + (day.upBytes ?? 0)) / 1_000_000_000
            }
        }
        func text(_ value: Double) -> String {
            switch self {
            // Together they are hours, never "7 days".
            case .hours: value < 24 ? Format.duration(value * 3600) : "\(Int(value.rounded()).formatted()) h"
            case .energy: String(format: value < 1 ? "%.2f kWh" : "%.1f kWh", value)
            case .cost: value.formatted(.currency(code: "EUR"))
            case .heat: value > 0 ? String(format: "%.0f °C", value) : "–"
            case .tokens: "\(Format.count(Int(value))) tokens"
            case .data: value < 1 ? String(format: "%.0f MB", value * 1000) : String(format: "%.1f GB", value)
            }
        }
        /// A temperature does not add up.
        func total(_ values: [Double]) -> Double {
            self == .heat ? values.max() ?? 0 : values.reduce(0, +)
        }
    }

    @EnvironmentObject private var connection: ConnectionManager
    @AppStorage("usage.centsPerKwh") private var cents = 0.0
    @AppStorage("days.count") private var count = 30
    @State private var measure: Measure = .hours
    @State private var days: [UsageDay]?
    @State private var error: String?
    @State private var chosen: Date?
    @State private var askPrice = false
    @State private var price = ""

    /// From the first day on which something was noted.
    static func known(_ days: [UsageDay]) -> [UsageDay] {
        Array(days.drop { ($0.onS ?? 0) == 0 && $0.requests == 0 && $0.wattHours == 0 })
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.md) {
                if let error { Notice(level: "bad", text: error).nexCard() }
                if let days {
                    if days.isEmpty {
                        EmptyStateView(systemImage: "calendar", title: "Nothing noted yet",
                                       message: "From now on the laptop notes each day by itself. Look again tomorrow.")
                    } else {
                        tiles(days)
                        chart(days)
                        list(days)
                    }
                } else if error == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(Spacing.md)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .nexCanvas()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Time", selection: $count) {
                        Text("7 days").tag(7)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("A year").tag(365)
                    }
                    Button("Electricity price", systemImage: "eurosign") { ask() }
                    if let days, !days.isEmpty { ShareLink(item: Self.table(days), subject: Text("Days of the laptop")) { Label("Export as a table", systemImage: "tablecells") } }
                } label: { Text(count == 365 ? "A year" : "\(count) days") }
            }
        }
        .task(id: count) { await load() }
        .refreshable { await load() }
        .alert("Electricity price", isPresented: $askPrice) {
            TextField("Cents per kWh", text: $price).keyboardType(.decimalPad)
            Button("Save") { cents = min(max(Double(price.replacingOccurrences(of: ",", with: ".")) ?? 0, 0), 1000) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("How many cents you pay for one kWh. It is on your electricity bill.") }
    }

    private func ask() {
        price = cents > 0 ? cents.formatted(.number.grouping(.never)) : ""
        askPrice = true
    }

    private func load() async {
        do {
            let all = try await connection.call { try await $0.usage(days: count) }.days
            days = Self.known(all)
            error = all.last?.onS == nil ? "Nex Bridge on the laptop is older than 5.4, so hours and heat are missing. Update it in Settings > Updates." : nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    // MARK: Parts

    private func tiles(_ days: [UsageDay]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: Spacing.sm)], spacing: Spacing.sm) {
            ForEach(Measure.allCases) { item in
                Button {
                    Haptics.selection()
                    measure = item
                    if item == .cost, cents == 0 { ask() }
                } label: { tile(item, days) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(measure == item ? .isSelected : [])
            }
        }
    }

    private func tile(_ item: Measure, _ days: [UsageDay]) -> some View {
        let total = item.total(days.map { item.value($0, cents: cents) })
        return VStack(alignment: .leading, spacing: 6) {
            Image(systemName: item.icon).font(.subheadline.weight(.semibold)).foregroundStyle(item.tint)
            Text(item == .cost && cents == 0 ? "Set price" : item.text(total))
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(item.rawValue).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.sm)
        .background(measure == item ? item.tint.opacity(0.16) : Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(measure == item ? item.tint.opacity(0.6) : Theme.cardStroke, lineWidth: 1)
        }
    }

    private func marked(_ days: [UsageDay]) -> UsageDay? {
        guard let chosen else { return nil }
        return days.first { $0.date.map { Calendar.current.isDate($0, inSameDayAs: chosen) } ?? false }
    }

    private func chart(_ days: [UsageDay]) -> some View {
        let shown = marked(days) ?? days.last
        return VStack(alignment: .leading, spacing: Spacing.sm) {
            HStack(alignment: .firstTextBaseline) {
                Text(measure.rawValue).font(NexFont.heading)
                Spacer()
                if let shown {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(measure.text(measure.value(shown, cents: cents))).font(NexFont.number)
                        Text(Self.name(shown)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Chart(days) { day in
                BarMark(x: .value("Day", day.date ?? .now, unit: .day), y: .value(measure.rawValue, measure.value(day, cents: cents)), width: .ratio(0.7))
                    .foregroundStyle(measure.tint.opacity(shown?.id == day.id ? 1 : 0.5))
                    .cornerRadius(3)
            }
            .chartXSelection(value: $chosen)
            .chartXScale(domain: span(days))
            .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) }
            .frame(height: 190)
            if measure == .energy || measure == .cost {
                Text("Graphics card and processor only. Screen, memory and the charger's own loss come on top, and Windows does not measure them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .nexCard()
    }

    /// A few days alone would be drawn as huge blocks.
    private func span(_ days: [UsageDay]) -> ClosedRange<Date> {
        let today = Calendar.current.startOfDay(for: .now)
        let end = today.addingTimeInterval(86_400)
        let first = days.compactMap(\.date).min() ?? today
        return min(first, today.addingTimeInterval(-6 * 86_400))...end
    }

    private func list(_ days: [UsageDay]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeader(title: "Day by day").padding(.bottom, Spacing.xs)
            ForEach(days.reversed()) { day in
                row(day)
                if day.id != days.first?.id { Divider() }
            }
        }
        .nexCard()
    }

    private func row(_ day: UsageDay) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.name(day)).font(.subheadline.weight(.medium))
                Text(detail(day)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: Spacing.xs)
            Text(measure.text(measure.value(day, cents: cents))).font(.subheadline.weight(.semibold)).monospacedDigit()
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private func detail(_ day: UsageDay) -> String {
        var parts: [String] = []
        if measure != .hours, let on = day.onS, on > 0 { parts.append("on for \(Format.duration(on))") }
        if let battery = day.batteryS, battery > 300 { parts.append("\(Format.duration(battery)) on battery") }
        if measure != .energy, day.wattHours > 0 { parts.append(Measure.energy.text(day.wattHours / 1000)) }
        if measure != .heat, let hot = day.maxTempC { parts.append(String(format: "%.0f °C", hot)) }
        if day.requests > 0 { parts.append("\(day.requests) requests") }
        if parts.isEmpty { return (day.onS ?? 0) > 0 ? "nothing else noted" : "off" }
        return parts.joined(separator: ", ")
    }

    static func name(_ day: UsageDay) -> String {
        guard let date = day.date else { return day.day }
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    static func table(_ days: [UsageDay]) -> String {
        func number(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "" }
        let lines = days.map { day in
            [day.day, number(day.onS.map { $0 / 3600 }), number(day.batteryS.map { $0 / 3600 }), number(day.wattHours), number(day.maxTempC),
             String(day.requests), String(day.promptTokens), String(day.outputTokens), number(day.downBytes.map { $0 / 1e6 }), number(day.upBytes.map { $0 / 1e6 })]
                .joined(separator: ",")
        }
        return (["Day,Hours on,Hours on battery,Wh,Hottest °C,Requests,Tokens read,Tokens written,MB down,MB up"] + lines).joined(separator: "\n") + "\n"
    }
}

extension UsageDay {
    private static let parser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    var date: Date? { Self.parser.date(from: day) }
    var wattHours: Double { gpuWh + (cpuWh ?? 0) }
}

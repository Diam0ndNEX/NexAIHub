import WidgetKit
import SwiftUI

// MARK: - NexStatusWidget (M21 phase 3 item 9)

/// Home-screen widget: model ready or not + latest speed, RAM
/// available and battery — from the snapshot the app writes when it
/// goes to the background. A stale snapshot is labelled as such.
struct NexStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NexStatusWidget",
                            provider: NexStatusProvider()) { entry in
            NexStatusWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("NexCore status")
        .description("Model, RAM and battery on your laptop.")
        .supportedFamilies([.systemSmall, .systemMedium,
                            .accessoryRectangular, .accessoryInline])
    }
}

struct NexStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> NexStatusEntry {
        NexStatusEntry(snapshot: WidgetSnapshot.Data(
            t: Date().timeIntervalSince1970,
            modelState: "ready",
            modelName: "Qwen4-35B-A3B",
            genTps: 41,
            ramAvailableMb: 12800,
            batteryPercent: 80,
            onAc: true))
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (NexStatusEntry) -> Void) {
        completion(current())
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<NexStatusEntry>) -> Void) {
        // The app reloads the timeline whenever it writes a new
        // snapshot (background transition / launch), so one entry is
        // all this provider needs.
        completion(Timeline(entries: [current()], policy: .atEnd))
    }

    private func current() -> NexStatusEntry {
        NexStatusEntry(snapshot: WidgetSnapshot.read()
            ?? WidgetSnapshot.Data(t: 0))
    }
}

struct NexStatusEntry: TimelineEntry {
    let date = Date()
    let snapshot: WidgetSnapshot.Data
}

struct NexStatusWidgetView: View {
    var entry: NexStatusEntry
    @Environment(\.widgetFamily) private var family

    private var snapshot: WidgetSnapshot.Data { entry.snapshot }
    private var neverSynced: Bool { snapshot.t == 0 }
    private var isOld: Bool {
        Date().timeIntervalSince1970 - snapshot.t > WidgetSnapshot.staleAfterS
    }
    private let ember = Color(red: 1, green: 0.48, blue: 0.24)

    private var headline: String {
        switch snapshot.modelState {
        case "ready", "running": "Ready"
        case "loading", "starting": "Loading"
        case "crashed": "Crashed"
        case "stopped": "Off"
        default: "Unknown"
        }
    }

    private var speed: String? {
        snapshot.genTps.map { String(format: "%.0f tok/s", $0) }
    }
    private var ram: String {
        snapshot.ramAvailableMb.map { String(format: "%.1f GB", $0 / 1024) } ?? "–"
    }
    private var battery: String {
        snapshot.batteryPercent.map { String(format: "%.0f %%", $0) } ?? "–"
    }
    private var synced: Text {
        Text(Date(timeIntervalSince1970: snapshot.t), style: .relative)
    }

    var body: some View {
        if neverSynced {
            Text("Open NexCore once").font(.caption)
        } else {
            switch family {
            case .accessoryInline:
                Text("Model \(headline.lowercased()), \(ram) free")
            case .accessoryRectangular:
                VStack(alignment: .leading) {
                    Text("Model \(headline.lowercased())").font(.headline)
                    Text("\(ram) RAM free")
                    Text("Battery \(battery)")
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            case .systemMedium:
                HStack(alignment: .top) {
                    model
                    Spacer()
                    VStack(alignment: .leading, spacing: 8) {
                        fact("RAM free", ram)
                        fact(snapshot.onAc == false ? "On battery" : "Plugged in", battery)
                    }
                }
            default:
                model
            }
        }
    }

    private var model: some View {
        VStack(alignment: .leading, spacing: 3) {
            Circle()
                .fill(headline == "Ready" ? ember : Color.secondary)
                .frame(width: 10, height: 10)
            Spacer(minLength: 0)
            Text(headline)
                .font(.system(.title3).weight(.semibold).width(.expanded))
            if let speed { Text(speed).font(.subheadline) }
            HStack(spacing: 3) {
                synced
                Text("ago")
            }
            .font(.caption2)
            .foregroundStyle(isOld ? ember : Color.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(.body).weight(.semibold)).monospacedDigit()
        }
    }
}

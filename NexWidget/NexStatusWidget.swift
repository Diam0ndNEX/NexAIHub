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
        .configurationDisplayName("Nex AI status")
        .description("Model, RAM and battery on your laptop.")
        .supportedFamilies([.systemSmall])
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

    private var isStale: Bool {
        entry.snapshot.t > 0
            && Date().timeIntervalSince1970 - entry.snapshot.t
                > WidgetSnapshot.staleAfterS
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if entry.snapshot.t == 0 {
                Label("Open Nex AI once to sync",
                      systemImage: "app.badge")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text(modelLine)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(ramLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(batteryLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(isStale ? "stale — open Nex AI"
                             : "synced \(relativeTime)")
                    .font(.system(size: 8))
                    .foregroundStyle(isStale ? .orange : Color.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
    }

    private var modelLine: String {
        let state = entry.snapshot.modelState ?? "unknown"
        if let tps = entry.snapshot.genTps {
            return "Model \(state) · \(String(format: "%.0f", tps)) t/s"
        }
        return "Model \(state)"
    }

    private var ramLine: String {
        guard let available = entry.snapshot.ramAvailableMb else {
            return "RAM —"
        }
        return String(format: "RAM %.1f GB free", available / 1024.0)
    }

    private var batteryLine: String {
        guard let percent = entry.snapshot.batteryPercent else {
            return "Battery —"
        }
        let power = entry.snapshot.onAc == true ? "plugged in"
                                                : "on battery"
        return String(format: "Battery %.0f%% %@", percent, power)
    }

    private var relativeTime: String {
        let seconds = Date().timeIntervalSince1970 - entry.snapshot.t
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        return "\(Int(seconds / 3600)) h ago"
    }
}
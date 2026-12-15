import SwiftUI
import Charts

// MARK: - HistoryChartsView

/// Swift Charts history (DESIGN.md "Dashboard"): GPU %, VRAM GB, temperature
/// over last N minutes. Segmented control 5 / 10 / 30 min.
struct HistoryChartsView: View {
    @EnvironmentObject private var systemMonitor: SystemMonitor
    let windowSeconds: Int
    
    @State private var selectedChart = 0
    
    private var filteredHistory: [SystemSample] {
        let cutoff = Date().addingTimeInterval(-Double(windowSeconds))
        return systemMonitor.history.filter { sample in
            guard let t = sample.t else { return false }
            let date = Date(timeIntervalSince1970: t)
            return date > cutoff
        }
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Picker("Chart", selection: $selectedChart) {
                Text("GPU %").tag(0)
                Text("VRAM").tag(1)
                Text("Temp").tag(2)
            }
            .pickerStyle(.segmented)
            
            if filteredHistory.isEmpty {
                GlassCard {
                    Text("No history yet. Stats appear here once the laptop reports.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            } else {
                GlassCard {
                    chartView
                        .frame(height: 160)
                }
            }
        }
    }
    
    @ViewBuilder
    private var chartView: some View {
        switch selectedChart {
        case 0:
            gpuChart
        case 1:
            vramChart
        default:
            tempChart
        }
    }
    
    private var gpuChart: some View {
        Chart(filteredHistory) { sample in
            if let t = sample.t, let pct = sample.gpu?.utilPct {
                AreaMark(
                    x: .value("Time", Date(timeIntervalSince1970: t)),
                    y: .value("GPU %", pct)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [Theme.accentCyan.opacity(0.3), Theme.accentCyan.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .interpolationMethod(.catmullRom)
                
                LineMark(
                    x: .value("Time", Date(timeIntervalSince1970: t)),
                    y: .value("GPU %", pct)
                )
                .foregroundStyle(Theme.accentCyan)
                .interpolationMethod(.catmullRom)
            }
        }
        .chartYScale(domain: 0...100)
        .chartYAxisLabel("GPU %")
    }
    
    private var vramChart: some View {
        Chart(filteredHistory) { sample in
            if let t = sample.t, let mb = sample.gpu?.vramUsedMb {
                AreaMark(
                    x: .value("Time", Date(timeIntervalSince1970: t)),
                    y: .value("VRAM", mb / 1024)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [Theme.accentViolet.opacity(0.3), Theme.accentViolet.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .interpolationMethod(.catmullRom)
                
                LineMark(
                    x: .value("Time", Date(timeIntervalSince1970: t)),
                    y: .value("VRAM", mb / 1024)
                )
                .foregroundStyle(Theme.accentViolet)
                .interpolationMethod(.catmullRom)
            }
        }
        .chartYAxisLabel("VRAM (GB)")
    }
    
    private var tempChart: some View {
        Chart(filteredHistory) { sample in
            if let t = sample.t, let temp = sample.gpu?.tempC {
                AreaMark(
                    x: .value("Time", Date(timeIntervalSince1970: t)),
                    y: .value("Temp", temp)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [Theme.warning.opacity(0.3), Theme.warning.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .interpolationMethod(.catmullRom)
                
                LineMark(
                    x: .value("Time", Date(timeIntervalSince1970: t)),
                    y: .value("Temp", temp)
                )
                .foregroundStyle(Theme.warning)
                .interpolationMethod(.catmullRom)
            }
        }
        .chartYAxisLabel("Temp (°C)")
    }
}
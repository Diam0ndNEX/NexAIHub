import SwiftUI

// MARK: - LiveTilesGrid

/// Grid of stat tiles (2 columns iPhone, 4 iPad per DESIGN.md): GPU %, VRAM,
/// GPU temp, GPU power, CPU %, RAM, Battery, Speed (last tok/s).
struct LiveTilesGrid: View {
    @EnvironmentObject private var systemMonitor: SystemMonitor
    @EnvironmentObject private var statsStore: StatsStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    
    private var columns: [GridItem] {
        sizeClass == .regular
            ? Array(repeating: GridItem(.flexible(), spacing: Spacing.sm), count: 4)
            : Array(repeating: GridItem(.flexible(), spacing: Spacing.sm), count: 2)
    }
    
    var body: some View {
        LazyVGrid(columns: columns, spacing: Spacing.sm) {
            if let sample = systemMonitor.latest {
                gpuUtilTile(sample)
                vramTile(sample)
                gpuTempTile(sample)
                gpuPowerTile(sample)
                cpuTile(sample)
                ramTile(sample)
                batteryTile(sample)
                speedTile
            } else {
                ForEach(0..<8, id: \.self) { _ in
                    ShimmerView(height: 100, cornerRadius: Radii.button)
                }
            }
        }
    }
    
    // MARK: - Individual tiles
    
    private func gpuUtilTile(_ sample: SystemSample) -> some View {
        StatTile(
            title: "GPU",
            value: sample.gpu?.utilPct.map { "\(Int($0))%" } ?? "--",
            subtitle: sample.gpu?.name,
            systemImage: "cpu",
            tint: Theme.accentCyan
        )
    }
    
    private func vramTile(_ sample: SystemSample) -> some View {
        StatTile(
            title: "VRAM",
            value: vramText(sample),
            systemImage: "memorychip",
            tint: Theme.accentViolet
        )
    }
    
    private func vramText(_ sample: SystemSample) -> String {
        guard let gpu = sample.gpu,
              let used = gpu.vramUsedMb,
              let total = gpu.vramTotalMb,
              total > 0 else { return "--" }
        let usedGB = used / 1024
        let totalGB = total / 1024
        return String(format: "%.1f / %.1f GB", usedGB, totalGB)
    }
    
    private func gpuTempTile(_ sample: SystemSample) -> some View {
        StatTile(
            title: "GPU Temp",
            value: sample.gpu?.tempC.map { "\(Int($0))°C" } ?? "--",
            systemImage: "thermometer",
            tint: Theme.warning
        )
    }
    
    private func gpuPowerTile(_ sample: SystemSample) -> some View {
        StatTile(
            title: "GPU Power",
            value: sample.gpu?.powerW.map { "\(Int($0)) W" } ?? "--",
            systemImage: "bolt",
            tint: Theme.info
        )
    }
    
    private func cpuTile(_ sample: SystemSample) -> some View {
        StatTile(
            title: "CPU",
            value: sample.cpuPct.map { "\(Int($0))%" } ?? "--",
            systemImage: "processor",
            tint: Theme.accentCyan
        )
    }
    
    private func ramTile(_ sample: SystemSample) -> some View {
        StatTile(
            title: "RAM",
            value: ramText(sample),
            systemImage: "memorychip.circle",
            tint: Theme.accentViolet
        )
    }
    
    private func ramText(_ sample: SystemSample) -> String {
        guard let used = sample.ramUsedMb,
              let total = sample.ramTotalMb,
              total > 0 else { return "--" }
        let usedGB = used / 1024
        let totalGB = total / 1024
        return String(format: "%.1f / %.1f GB", usedGB, totalGB)
    }
    
    private func batteryTile(_ sample: SystemSample) -> some View {
        StatTile(
            title: "Battery",
            value: sample.battery?.percent.map { "\(Int($0))%" } ?? "--",
            subtitle: sample.battery?.charging == true ? "Charging" : nil,
            systemImage: sample.battery?.onAc == true ? "bolt.fill" : "battery.75percent",
            tint: (sample.battery?.percent ?? 100) > 20 ? Theme.success : Theme.warning
        )
    }
    
    private var speedTile: some View {
        StatTile(
            title: "Speed",
            value: statsStore.tokensPerS.map { String(format: "%.1f tok/s", $0) } ?? "--",
            systemImage: "speedometer",
            tint: Theme.accentCyan
        )
    }
}
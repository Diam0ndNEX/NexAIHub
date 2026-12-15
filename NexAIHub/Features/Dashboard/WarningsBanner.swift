import SwiftUI

// MARK: - WarningsBanner

/// Warnings banner (DESIGN.md "Dashboard"): VRAM > 95%, GPU temp >= 87°C,
/// laptop on battery. Shows when any warning is active.
struct WarningsBanner: View {
    let sample: SystemSample?
    
    private var warnings: [String] {
        guard let sample else { return [] }
        var result: [String] = []
        
        // VRAM > 95%
        if let gpu = sample.gpu,
           let used = gpu.vramUsedMb,
           let total = gpu.vramTotalMb,
           total > 0 {
            let pct = (used / total) * 100
            if pct > 95 {
                result.append("VRAM at \(Int(pct))%")
            }
        }
        
        // GPU temp >= 87°C
        if let temp = sample.gpu?.tempC, temp >= 87 {
            result.append("GPU hot (\(Int(temp))°C)")
        }
        
        // On battery
        if sample.battery?.onAc == false {
            result.append("Laptop on battery — speed will drop")
        }
        
        return result
    }
    
    var body: some View {
        if !warnings.isEmpty {
            GlassCard {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.warning)
                        Text("Warnings")
                            .font(.headline)
                    }
                    
                    ForEach(warnings, id: \.self) { warning in
                        HStack(spacing: Spacing.xs) {
                            Circle()
                                .fill(Theme.warning)
                                .frame(width: 4, height: 4)
                            Text(warning)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}
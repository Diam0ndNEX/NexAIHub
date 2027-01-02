import SwiftUI

/// Pages that open inside the Laptop tab.
enum LaptopPage: Hashable {
    case run, services, service(String), monitor, controls, inside(InsidePage)
}

/// The laptop on one screen: what one can do above, how it is below.
struct LaptopView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var system: SystemMonitor
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var terminal: TerminalStore
    @EnvironmentObject private var router: AppRouter

    private var onlyLooks: Bool { laptop.onlyLooks }

    var body: some View {
        NavigationStack(path: $router.laptopPath) {
            Page {
                if connection.linkState.isConnected {
                    header
                    if let problem = laptop.problems.first {
                        RowGroup {
                            Button { router.showCheckup = true } label: {
                                RowLabel(icon: "exclamationmark.triangle", title: problem.title, detail: laptop.problems.count > 1 ? "And \(laptop.problems.count - 1) more" : "Tap to see what helps", chevron: true)
                            }
                        }
                    }
                    if !onlyLooks { tools }
                } else {
                    OfflineCard()
                }
            } trailing: {
                if connection.linkState.isConnected { state }
            }
            .navigationTitle("Laptop")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(RootToolbar())
            .refreshable {
                await connection.probe()
                await laptop.refreshAll()
            }
            .navigationDestination(for: LaptopPage.self) { page in
                switch page {
                case .run: RunPage()
                case .services: ServicesPage()
                case .service(let id): ServiceScreen(serviceID: id)
                case .monitor: MonitorPage()
                case .controls: ControlsPage()
                case .inside(let inside): InsidePageView(page: inside, close: {})
                }
            }
        }
        .onAppear {
            services.addConsumer()
            system.addConsumer()
            Task { if laptop.status?.terminalEnabled == true { await terminal.refresh() } }
        }
        .onDisappear {
            services.removeConsumer()
            system.removeConsumer()
        }
    }

    private var header: some View {
        HStack(spacing: Spacing.md) {
            VStack(alignment: .leading, spacing: 3) {
                Text(connection.activeConnection?.name ?? "Laptop").font(NexFont.hero).lineLimit(1).minimumScaleFactor(0.6)
                Text(way).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !onlyLooks {
                Button { router.showScreen = true } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "display").font(.system(size: 26, weight: .light))
                        Text("Screen").font(.caption.weight(.semibold))
                    }
                    .frame(width: 118, height: 76)
                    .background(LinearGradient(colors: [Theme.blue.opacity(0.35), Theme.violet.opacity(0.28), Theme.accent.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Use the laptop's screen")
            }
        }
    }
    private var way: String {
        guard case .connected(let endpoint, let ms) = connection.linkState else { return "" }
        return (endpoint.fingerprint != nil ? "At home" : "Connected") + ", \(ms) ms"
    }

    private var tools: some View {
        RowGroup {
            Button { router.showLaptopFiles = true } label: {
                RowLabel(icon: "folder", title: "Files", value: system.latest?.disk?.freeGb.map { String(format: "%.0f GB free", $0) } ?? "", chevron: true)
            }
            NavigationLink(value: LaptopPage.run) {
                RowLabel(icon: "terminal", title: "Terminal and commands", value: terminal.terminals.isEmpty ? "" : "\(terminal.terminals.count) open", chevron: true)
            }
            NavigationLink(value: LaptopPage.inside(.apps)) { RowLabel(icon: "macwindow.on.rectangle", title: "Apps and windows", chevron: true) }
            Button { router.showProjects = true } label: { RowLabel(icon: "arrow.triangle.branch", title: "Projects", chevron: true) }
            Button { router.showAutomations = true } label: { RowLabel(icon: "bolt.badge.clock", title: "Automation", chevron: true) }
            Button { router.showKeeps = true } label: { RowLabel(icon: "archivebox", title: "Folder backups", chevron: true) }
            NavigationLink(value: LaptopPage.controls) { RowLabel(icon: "switch.2", title: "Controls", value: "Volume, lock, power", chevron: true) }
        }
    }

    // MARK: How it is

    private struct Cell: Identifiable {
        var id: String
        var icon: String
        var value: String
        var open: () -> Void
    }
    private var cells: [Cell] {
        let s = system.latest
        let running = services.services.filter { $0.running }.count
        let inside: (InsidePage) -> Void = { router.laptopPath = [.inside($0)] }
        return [
            Cell(id: "Battery", icon: s?.battery?.onAc == true ? "battery.100percent.bolt" : "battery.75percent", value: s?.battery?.percent.map { String(format: "%.0f %%", $0) } ?? "–") { inside(.battery) },
            Cell(id: "Memory", icon: "memorychip", value: s?.ramAvailableMb.map { String(format: "%.0f GB free", $0 / 1024) } ?? "–") { router.showProcesses = true },
            Cell(id: "Heat and graphs", icon: "thermometer.medium", value: s?.gpu?.tempC.map { String(format: "%.0f°", $0) } ?? "–") { router.laptopPath = [.monitor] },
            Cell(id: "Network", icon: "wifi", value: s?.net?.downBps.map { Format.rate($0) } ?? "–") { inside(.network) },
            Cell(id: "On today", icon: "calendar", value: s?.uptimeS.map { "since \(Format.duration($0))" } ?? "–") { inside(.days) },
            Cell(id: "Services", icon: "server.rack", value: services.services.isEmpty ? "–" : "\(running) of \(services.services.count) run") { router.laptopPath = [.services] },
            Cell(id: "Logs", icon: "doc.text.magnifyingglass", value: "Search all") { router.showLogSearch = true },
            Cell(id: "Brightness", icon: "sun.max", value: "And power mode") { inside(.display) },
            Cell(id: "Programs", icon: "square.stack.3d.up", value: "And updates") { inside(.programs) },
            Cell(id: "More", icon: "laptopcomputer", value: "Crashes, startup") { router.inside = InsideStart(page: nil) },
        ]
    }

    private var state: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("How it is").font(NexFont.heading).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 1), GridItem(.flexible(), spacing: 1)], spacing: 1) {
                ForEach(cells) { cell in
                    Button(action: cell.open) {
                        HStack(spacing: 11) {
                            Image(systemName: cell.icon).font(.system(size: 15)).foregroundStyle(.secondary).frame(width: 20)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(cell.id).font(.footnote.weight(.medium))
                                Text(cell.value).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 13)
                        .frame(minHeight: 50)
                        .background(Theme.surface)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Theme.cardStroke)
            .clipShape(RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
        }
    }
}

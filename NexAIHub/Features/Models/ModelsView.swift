import SwiftUI
import UIKit

// MARK: - ModelsView

/// Models tab (M6 chunk 1, DESIGN.md "Models"): searchable model list with
/// Loaded/Vision badges and a load sheet with context-length presets.
/// Load / unload go through ModelStore.
struct ModelsView: View {
    @EnvironmentObject private var modelStore: ModelStore

    @State private var search = ""
    @State private var loadingModel: ModelInfo?
    @State private var showConnections = false

    private var filteredModels: [ModelInfo] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return modelStore.models }
        return modelStore.models.filter { model in
            model.displayName.lowercased().contains(query)
                || model.key.lowercased().contains(query)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if modelStore.models.isEmpty && modelStore.isLoading {
                    loadingState
                } else if modelStore.models.isEmpty {
                    emptyState
                } else {
                    modelList
                }
            }
            .background(AppBackground())
            .navigationTitle("Models")
            .searchable(text: $search,
                        placement: .navigationBarDrawer(displayMode: .always))
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    ConnectionBadge { showConnections = true }
                }
            }
            .sheet(isPresented: $showConnections) {
                ConnectionsSheet()
            }
            .sheet(item: $loadingModel) { model in
                LoadModelSheet(model: model)
            }
        }
        .task { await modelStore.refresh() }
        .refreshable { await modelStore.refresh() }
    }

    // MARK: - States

    private var loadingState: some View {
        ShimmerRowsView(count: 6, rowHeight: 64)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        EmptyStateView(
            systemImage: "cpu",
            title: modelStore.error == nil ? "No models found" : "Can't reach your laptop",
            message: modelStore.error ?? "LM Studio returned an empty model list.",
            actionTitle: "Retry",
            action: { Task { await modelStore.refresh() } })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - List

    private var modelList: some View {
        List {
            ForEach(filteredModels) { model in
                Button {
                    Haptics.tap()
                    loadingModel = model
                } label: {
                    ModelRowView(model: model)
                }
                .buttonStyle(.plain)
                .accessibilityHint(model.loaded == true
                    ? "Open model details" : "Load this model")
                .hoverEffect(.highlight)
                .contextMenu { modelMenu(model) }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .overlay {
            if filteredModels.isEmpty, !search.isEmpty {
                EmptyStateView(systemImage: "magnifyingglass",
                               title: "No results",
                               message: "Nothing matches this search on the laptop.")
            }
        }
    }

    /// M8 context menu: load sheet, unload, copy the model key.
    @ViewBuilder
    private func modelMenu(_ model: ModelInfo) -> some View {
        Button {
            Haptics.tap()
            loadingModel = model
        } label: {
            Label("Load details…", systemImage: "arrow.down.circle")
        }
        if model.loaded == true {
            Button {
                Haptics.tap()
                Task { await modelStore.unload(key: model.key) }
            } label: {
                Label("Unload", systemImage: "eject")
            }
        }
        Button {
            UIPasteboard.general.string = model.key
            Haptics.success()
        } label: {
            Label("Copy model key", systemImage: "doc.on.doc")
        }
    }
}

// MARK: - LoadModelSheet

/// Load sheet (DESIGN.md "Models"): context-length presets 8K-128K, the
/// "replaces the current model" warning, a big Load button, then a progress
/// view with elapsed seconds and a success/failure result.
struct LoadModelSheet: View {
    let model: ModelInfo

    @EnvironmentObject private var modelStore: ModelStore
    @Environment(\.dismiss) private var dismiss

    static let presets: [Int] = [8192, 16384, 32768, 65536, 131072]

    @State private var contextLength: Int?
    @State private var showCustomSlider = false
    @State private var customContext: Double = 16384
    @State private var elapsed = 0
    @State private var timer: Task<Void, Never>?
    @State private var result: LoadOutcome?

    private enum LoadOutcome {
        case success(seconds: Double?)
        case failure(String)
    }

    private var effectiveContext: Int? {
        showCustomSlider ? Int(customContext) : contextLength
    }

    private var isReplacingCurrentModel: Bool {
        if let loadedKey = modelStore.loadedKey, loadedKey != model.key {
            return true
        }
        return model.loaded == true
    }

    var body: some View {
        NavigationStack {
            Group {
                switch result {
                case .success(let seconds):
                    successResult(seconds)
                case .failure(let message):
                    failureResult(message)
                case nil:
                    if modelStore.loadingKey != nil {
                        progressView
                    } else {
                        configuration
                    }
                }
            }
            .navigationTitle(model.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        Haptics.tap()
                        dismiss()
                    }
                    .disabled(modelStore.loadingKey != nil)
                }
            }
        }
        .onAppear {
            // Pre-select the model's own max context when it is a preset.
            if let maxContext = model.maxContext,
               Self.presets.contains(maxContext) {
                contextLength = maxContext
            }
        }
        .onDisappear { timer?.cancel() }
    }

    // MARK: - Configuration

    private var configuration: some View {
        Form {
            Section("Context length") {
                Picker("Preset", selection: presetBinding) {
                    Text("Model default").tag(Int?.none)
                    ForEach(Self.presets, id: \.self) { preset in
                        Text(ModelsFormatting.contextLabel(preset))
                            .tag(Int?.some(preset))
                    }
                    Text("Custom").tag(Int?.some(-1))
                }
                if showCustomSlider {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Context")
                            Spacer()
                            Text(ModelsFormatting.contextLabel(Int(customContext)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $customContext, in: 2048...131072, step: 2048)
                    }
                }
            }

            if isReplacingCurrentModel {
                Section {
                    Label("Loading replaces the current model and can take 1-3 minutes.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.warning)
                }
            }

            Section {
                if let loaded = modelStore.loadedModel {
                    HStack {
                        Text("Currently loaded")
                        Spacer()
                        Text(loaded.displayName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Button(role: .destructive) {
                    Task { await modelStore.unload(key: model.key) }
                } label: {
                    Label("Unload this model", systemImage: "eject")
                }
                .disabled(modelStore.loadedKey == nil || model.loaded != true)
                Button {
                    Task { await modelStore.unload(key: nil) }
                } label: {
                    Label("Unload all models", systemImage: "eject.fill")
                }
                .disabled(modelStore.loadedKey == nil)
            }

            Section {
                GradientButton(title: "Load", systemImage: "arrow.down.circle.fill",
                               isDisabled: modelStore.loadingKey != nil) {
                    startLoad()
                }
            } footer: {
                if let meta = metaSummary, !meta.isEmpty {
                    Text(meta)
                }
            }
        }
    }

    private var presetBinding: Binding<Int?> {
        Binding(
            get: { showCustomSlider ? -1 : contextLength },
            set: { newValue in
                switch newValue {
                case nil:
                    showCustomSlider = false
                    contextLength = nil
                case -1:
                    showCustomSlider = true
                    contextLength = nil
                default:
                    showCustomSlider = false
                    contextLength = newValue
                }
            })
    }

    private var metaSummary: String? {
        var pieces: [String] = []
        if let quant = model.quant, !quant.isEmpty { pieces.append(quant) }
        if let size = model.sizeBytes, size > 0 {
            pieces.append(ModelRowView.formatBytes(size))
        }
        if let params = model.params, !params.isEmpty { pieces.append(params) }
        return pieces.isEmpty ? nil : pieces.joined(separator: " · ")
    }

    // MARK: - Progress

    private var progressView: some View {
        VStack(spacing: Spacing.md) {
            ProgressView()
                .controlSize(.large)
            Text("Loading \(model.displayName)…")
                .font(.headline)
            Text(elapsedText)
                .font(.system(.title2, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text("Loading replaces the current model and can take 1-3 minutes.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var elapsedText: String {
        if elapsed < 60 { return "\(elapsed) s" }
        return String(format: "%d:%02d min", elapsed / 60, elapsed % 60)
    }

    // MARK: - Result

    private func successResult(_ seconds: Double?) -> some View {
        VStack(spacing: Spacing.md) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(Theme.success)
            Text("Model loaded")
                .font(.title3.bold())
            if let seconds {
                Text(String(format: "Loaded in %.1f s", seconds))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            GradientButton(title: "Done") {
                Haptics.tap()
                dismiss()
            }
            .frame(maxWidth: 260)
        }
        .padding(Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func failureResult(_ message: String) -> some View {
        VStack(spacing: Spacing.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 52))
                .foregroundStyle(Theme.danger)
            Text("Load failed")
                .font(.title3.bold())
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: Spacing.sm) {
                GradientButton(title: "Try again") {
                    Haptics.tap()
                    result = nil
                    elapsed = 0
                }
                .frame(maxWidth: 200)
                Button("Close") {
                    Haptics.tap()
                    dismiss()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions

    private func startLoad() {
        Haptics.tap()
        elapsed = 0
        timer?.cancel()
        timer = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                elapsed += 1
            }
        }
        Task { @MainActor in
            let ok = await modelStore.load(key: model.key,
                                           contextLength: effectiveContext)
            timer?.cancel()
            timer = nil
            if ok {
                result = .success(seconds: Double(elapsed))
            } else {
                result = .failure(modelStore.error
                    ?? "The bridge could not load this model.")
            }
        }
    }
}

// MARK: - ModelRowView

/// One model row: display name, `quant · size · params` meta line and the
/// Loaded / Vision badges (DESIGN.md "Models").
struct ModelRowView: View {
    let model: ModelInfo

    private var metaLine: String {
        var pieces: [String] = []
        if let quant = model.quant, !quant.isEmpty { pieces.append(quant) }
        if let size = model.sizeBytes, size > 0 {
            pieces.append(Self.formatBytes(size))
        }
        if let params = model.params, !params.isEmpty { pieces.append(params) }
        return pieces.joined(separator: " · ")
    }

    /// Human-readable byte size, e.g. "4.7 GB" / "512 MB".
    static func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_048_576.0
        if mb >= 1024 {
            let gb = mb / 1024.0
            return String(format: "%.1f GB", gb)
        }
        return String(format: "%.0f MB", mb)
    }

    var body: some View {
        HStack(spacing: Spacing.sm) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(model.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if model.loaded == true {
                        PillBadge(text: "Loaded", systemImage: "checkmark.circle.fill",
                                  tint: Theme.success)
                    }
                    if model.vision == true {
                        PillBadge(text: "Vision", systemImage: "eye.fill",
                                  tint: Theme.accent)
                    }
                }
                if !metaLine.isEmpty {
                    Text(metaLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if model.loaded == true,
                   let context = model.loadedContext ?? model.maxContext {
                    Text("Context: \(ModelsFormatting.contextLabel(context)) tokens")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Spacing.xs)
            Image(systemName: model.loaded == true
                ? "checkmark.seal.fill" : "square.and.arrow.down")
                .foregroundStyle(model.loaded == true
                    ? Theme.success : Color.secondary.opacity(0.5))
                .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// MARK: - Context label helper

/// Shared 8K/16K/... formatting for token counts.
enum ModelsFormatting {
    static func contextLabel(_ tokens: Int) -> String {
        if tokens >= 1024 {
            let k = Double(tokens) / 1024.0
            return k == k.rounded() ? "\(Int(k))K" : String(format: "%.1fK", k)
        }
        return "\(tokens)"
    }
}

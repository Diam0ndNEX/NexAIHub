import SwiftUI

// MARK: - ChatSettingsSheet

/// Per-chat settings sheet (M5 chunk 3, DESIGN.md "Chat"): preset picker,
/// system-prompt override, generation-parameter sliders with reset, and the
/// context meter. Edits write straight through to ConversationStore.
struct ChatSettingsSheet: View {
    let conversationID: UUID

    @EnvironmentObject private var conversationStore: ConversationStore
    @EnvironmentObject private var modelStore: ModelStore
    @Environment(\.dismiss) private var dismiss

    // Local editing state, seeded from the conversation on appear.
    @State private var systemPrompt = ""
    @State private var params = GenerationParams.empty
    @State private var seeded = false

    private var conversation: Conversation? {
        conversationStore.conversation(id: conversationID)
    }

    private var effectivePreset: Preset {
        PresetLibrary.resolve(conversation ?? Conversation())
    }

    private var estimatedTokens: Int {
        ContextMeter.estimatedTokens(conversation: conversation ?? Conversation())
    }

    private var contextLimit: Int? {
        ContextMeter.contextLimit(models: modelStore.models,
                                  modelKey: modelStore.modelKey(for: conversation?.model))
    }

    var body: some View {
        NavigationStack {
            Form {
                presetSection
                systemPromptSection
                parametersSection
                contextSection
            }
            .navigationTitle("Chat settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        Haptics.tap()
                        dismiss()
                    }
                }
            }
            .onAppear {
                guard !seeded, let conversation else { return }
                systemPrompt = conversation.systemPrompt ?? ""
                params = conversation.params ?? effectivePreset.params
                seeded = true
            }
        }
    }

    // MARK: - Preset

    private var presetSection: some View {
        Section("Preset") {
            Picker("Preset", selection: presetBinding) {
                ForEach(PresetLibrary.builtIns) { preset in
                    Text(preset.name).tag(Optional(preset.id))
                }
            }
        }
    }

    private var presetBinding: Binding<UUID?> {
        Binding(
            get: { conversation?.presetID },
            set: { newValue in
                guard var updated = conversation else { return }
                updated.presetID = newValue
                // Switching preset resets the parameter override to the new
                // preset's parameters (nil when the preset has none).
                let preset = PresetLibrary.builtIns.first(where: { $0.id == newValue })
                    ?? PresetLibrary.defaultPreset
                updated.params = preset.params.isEmpty ? nil : preset.params
                params = updated.params ?? GenerationParams.empty
                conversationStore.update(updated, debounce: false)
            })
    }

    // MARK: - System prompt

    private var systemPromptSection: some View {
        Section {
            TextEditor(text: $systemPrompt)
                .font(.callout)
                .frame(minHeight: 88)
                .onChange(of: systemPrompt) { _, value in
                    persistSystemPrompt(value)
                }
            if !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("Clear override") {
                    Haptics.tap()
                    systemPrompt = ""
                    persistSystemPrompt("")
                }
            }
        } header: {
            Text("System prompt")
        } footer: {
            Text("Empty = use the preset's prompt.")
        }
    }

    // MARK: - Parameters

    private var parametersSection: some View {
        Section {
            paramSlider("Temperature",
                        get: { params.temperature ?? 0.7 },
                        set: { params.temperature = $0; persistParams(params) },
                        range: 0...2,
                        format: { String(format: "%.2f", $0) })
            paramSlider("Top P",
                        get: { params.topP ?? 0.9 },
                        set: { params.topP = $0; persistParams(params) },
                        range: 0...1,
                        format: { String(format: "%.2f", $0) })
            paramSlider("Top K",
                        get: { Double(params.topK ?? 20) },
                        set: { params.topK = Int($0); persistParams(params) },
                        range: 1...100, step: 1,
                        format: { String(format: "%.0f", $0) })
            paramSlider("Min P",
                        get: { params.minP ?? 0.05 },
                        set: { params.minP = $0; persistParams(params) },
                        range: 0...0.5,
                        format: { String(format: "%.2f", $0) })
            paramSlider("Repeat penalty",
                        get: { params.repeatPenalty ?? 1.1 },
                        set: { params.repeatPenalty = $0; persistParams(params) },
                        range: 0.8...1.5,
                        format: { String(format: "%.2f", $0) })
            paramSlider("Max tokens",
                        get: { Double(params.maxTokens ?? 0) },
                        set: { params.maxTokens = $0 <= 0 ? nil : Int($0); persistParams(params) },
                        range: 0...8192, step: 128,
                        format: { $0 <= 0 ? "Unset" : String(format: "%.0f", $0) })
            Button("Reset to preset") {
                Haptics.tap()
                params = effectivePreset.params
                persistParams(params)
            }
            .disabled(params == effectivePreset.params)
        } header: {
            Text("Parameters")
        } footer: {
            Text("Overrides the preset for this chat only.")
        }
    }

    private func paramSlider(_ title: String,
                             get: @escaping () -> Double,
                             set: @escaping (Double) -> Void,
                             range: ClosedRange<Double>,
                             step: Double = 0.01,
                             format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(format(get()))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: get, set: set), in: range, step: step)
        }
    }

    // MARK: - Context

    private var contextSection: some View {
        Section("Context") {
            ContextMeterRow(estimated: estimatedTokens, limit: contextLimit)
        }
    }

    // MARK: - Persistence

    private func persistSystemPrompt(_ text: String) {
        guard var updated = conversation else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.systemPrompt = trimmed.isEmpty ? nil : text
        conversationStore.update(updated)
    }

    private func persistParams(_ newParams: GenerationParams) {
        params = newParams
        guard var updated = conversation else { return }
        updated.params = newParams.isEmpty ? nil : newParams
        conversationStore.update(updated)
    }
}
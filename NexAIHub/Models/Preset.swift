import Foundation

/// Generation parameters sent to a chat job. Only non-nil keys are encoded
/// (BRIDGE_API.md: "All `params` keys optional; only send what is set").
struct GenerationParams: Codable, Hashable {
    var temperature: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var repeatPenalty: Double?
    var maxTokens: Int?

    static let empty = GenerationParams()

    var isEmpty: Bool {
        temperature == nil && topP == nil && topK == nil
            && minP == nil && repeatPenalty == nil && maxTokens == nil
    }
}

/// A chat preset: system prompt + parameters. Built-ins are defined in code
/// and never saved; user presets are persisted to presets.json (M5).
struct Preset: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var systemPrompt: String?
    var params: GenerationParams
    var builtIn: Bool

    static func == (lhs: Preset, rhs: Preset) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum PresetLibrary {
    private static func fixedID(_ string: String) -> UUID {
        UUID(uuidString: string) ?? UUID()
    }

    static let defaultPreset = Preset(
        id: fixedID("00000000-0000-0000-0000-000000000001"),
        name: "Default (use LM Studio settings)",
        systemPrompt: nil,
        params: GenerationParams.empty,
        builtIn: true)

    static let coding = Preset(
        id: fixedID("00000000-0000-0000-0000-000000000002"),
        name: "Coding",
        systemPrompt: "You are an expert software engineer. Answer with precise, working code. Prefer short explanations and complete examples.",
        params: GenerationParams(temperature: 0.2, topP: 0.9, topK: 20, minP: 0.01,
                                 repeatPenalty: 1.05, maxTokens: nil),
        builtIn: true)

    static let precise = Preset(
        id: fixedID("00000000-0000-0000-0000-000000000003"),
        name: "Precise",
        systemPrompt: "Answer factually and concisely. State uncertainty instead of guessing.",
        params: GenerationParams(temperature: 0.4, topP: 0.85, topK: 10, minP: 0.05,
                                 repeatPenalty: 1.1, maxTokens: nil),
        builtIn: true)

    static let creative = Preset(
        id: fixedID("00000000-0000-0000-0000-000000000004"),
        name: "Creative",
        systemPrompt: "You are a creative writer. Be vivid, varied and original.",
        params: GenerationParams(temperature: 1.0, topP: 0.98, topK: 40, minP: 0.02,
                                 repeatPenalty: 1.0, maxTokens: nil),
        builtIn: true)

    static let builtIns: [Preset] = [defaultPreset, coding, precise, creative]

    /// The preset a conversation resolves to: its saved presetID when it
    /// matches a built-in, else the default. (User presets join in M5 sheet.)
    static func resolve(_ conversation: Conversation) -> Preset {
        builtIns.first(where: { $0.id == conversation.presetID }) ?? defaultPreset
    }
}
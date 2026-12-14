import Foundation
import AVFoundation

// MARK: - MessageSpeaker

/// Read-aloud for message rows (M5): AVSpeechSynthesizer, one message at a
/// time. Toggling the same message stops it.
@MainActor
final class MessageSpeaker: ObservableObject {
    @Published private(set) var speakingID: UUID?

    private let synthesizer = AVSpeechSynthesizer()

    func toggle(_ message: ChatMessage) {
        if speakingID == message.id {
            stop()
            return
        }
        stop()
        let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = 0.5
        synthesizer.speak(utterance)
        speakingID = message.id
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        speakingID = nil
    }
}
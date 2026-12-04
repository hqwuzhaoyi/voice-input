import AppKit
import Foundation

/// Plays subtle, low-volume macOS system sounds for dictation lifecycle feedback.
final class SoundFeedbackPlayer: Sendable {
    init() {}

    func playStart() {
        playSystemSound(named: "Tink", volume: 0.25)
    }

    func playStop() {
        playSystemSound(named: "Pop", volume: 0.25)
    }

    func playSuccess() {
        playSystemSound(named: "Glass", volume: 0.22)
    }

    func playError() {
        playSystemSound(named: "Basso", volume: 0.30)
    }

    private func playSystemSound(named name: String, volume: Float) {
        DispatchQueue.main.async {
            guard let original = NSSound(named: NSSound.Name(name)),
                  let sound = original.copy() as? NSSound
            else {
                return
            }
            sound.volume = volume
            sound.play()
        }
    }
}

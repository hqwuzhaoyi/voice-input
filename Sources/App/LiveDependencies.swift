import AppKit
import Foundation

@MainActor
extension AppCoordinator {
    /// Constructs the production `AppCoordinator` wired to live IO, Network, and Storage services.
    static func makeLive() -> AppCoordinator {
        let settingsStore = SettingsStore()
        let initialSettings = settingsStore.load()
        let soundPlayer = SoundFeedbackPlayer()

        return AppCoordinator(
            audioService: AudioRecordingService(),
            hotkeyService: HotkeyMonitorService(settings: initialSettings),
            pasteController: PasteController(),
            gatewayClient: VoiceGatewayClient(),
            realtimeClient: RealtimeTranscriptionClient(),
            llmClient: LLMRewriteClient(),
            keychain: KeychainStore(),
            settingsStore: settingsStore,
            historyStore: HistoryStore(),
            updateService: GitHubUpdateService(),
            onTerminateForUpdate: { NSApplication.shared.terminate(nil) },
            onSoundStart: { soundPlayer.playStart() },
            onSoundStop: { soundPlayer.playStop() },
            onSoundSuccess: { soundPlayer.playSuccess() },
            onSoundError: { soundPlayer.playError() },
            requestMic: { await SystemPermissions.requestMicrophoneAccess() },
            requestAccessibility: { SystemPermissions.requestAccessibilityPrompt() },
            requestInputMonitoring: { SystemPermissions.requestInputMonitoringPrompt() },
            openSystemSettings: { kind in SystemPermissions.openSystemSettings(for: kind) }
        )
    }
}

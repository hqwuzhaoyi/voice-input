import AppKit
import Foundation

@MainActor
extension AppCoordinator {
    /// Constructs the production `AppCoordinator` wired to live IO, Network, and Storage services.
    static func makeLive() -> AppCoordinator {
        let settingsStore = SettingsStore()
        let initialSettings = settingsStore.load()
        let soundPlayer = SoundFeedbackPlayer()
        let inputKeeper = InputKeeper()
        let airband = AirbandController(inputKeeper: inputKeeper, initialSettings: initialSettings)
        let audioService = AudioRecordingService(
            sharedInputKeeper: inputKeeper,
            fallbackPreparationHandler: { [weak airband] in
                await airband?.prepareForFallbackCapture()
            }
        )

        return AppCoordinator(
            audioService: audioService,
            hotkeyService: HotkeyMonitorService(settings: initialSettings),
            pasteController: PasteController(),
            gatewayClient: VoiceGatewayClient(),
            realtimeClient: RealtimeTranscriptionClient(),
            llmClient: LLMRewriteClient(),
            keychain: KeychainStore(),
            settingsStore: settingsStore,
            historyStore: HistoryStore(),
            airband: airband,
            mediaController: MediaPlaybackController(),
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

    /// Lightweight in-memory coordinator used when hosted by `XCTest` so unit test startup
    /// never accesses user Keychain items or system event taps.
    static func makeTestHost() -> AppCoordinator {
        AppCoordinator(
            audioService: TestHostAudioService(),
            hotkeyService: TestHostHotkeyService(),
            pasteController: TestHostPasteController(),
            gatewayClient: VoiceGatewayClient(),
            realtimeClient: RealtimeTranscriptionClient(),
            llmClient: LLMRewriteClient(),
            keychain: TestHostKeychainStore(),
            settingsStore: TestHostSettingsStore(),
            historyStore: TestHostHistoryStore()
        )
    }
}

private final class TestHostAudioService: AudioRecordingServicing, @unchecked Sendable {
    var audioLevelStream: AsyncStream<AudioLevelFrame> { AsyncStream { $0.finish() } }
    var pcmChunkStream: AsyncStream<AudioPCMChunk> { AsyncStream { $0.finish() } }
    func availableInputDevices() async -> [AudioDeviceInfo] { [] }
    func startRecording(deviceUID _: String?) async throws {}
    func stopRecording() async throws -> RecordingResult {
        RecordingResult(wavData: Data(), duration: 0, sampleRate: 16_000, byteCount: 0)
    }
    func cancelRecording() async {}
}

private final class TestHostHotkeyService: HotkeyMonitoringServicing, @unchecked Sendable {
    var eventStream: AsyncStream<HotkeyEvent> { AsyncStream { $0.finish() } }
    func start() async throws {}
    func stop() async {}
    func updateConfiguration(_: AppSettings) async {}
    func currentPermissions() async -> PermissionSnapshot { PermissionSnapshot() }
}

private final class TestHostPasteController: PasteControlling, @unchecked Sendable {
    func deliver(text _: String, restoreClipboard _: Bool) async -> DeliveryOutcome { .pasted }
}

private final class TestHostKeychainStore: KeychainStoring, Sendable {
    func read(key _: SecretKeyKind) throws -> String? { nil }
    func save(_: String, for _: SecretKeyKind) throws {}
    func delete(key _: SecretKeyKind) throws {}
}

private final class TestHostSettingsStore: SettingsStoring, Sendable {
    func load() -> AppSettings { .default }
    func save(_: AppSettings) {}
}

private actor TestHostHistoryStore: HistoryStoring {
    func loadEntries() async throws -> [TranscriptEntry] { [] }
    func append(_: TranscriptEntry) async throws {}
    func delete(id _: UUID) async throws {}
    func clearAll() async throws {}
}

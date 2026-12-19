import Foundation

// MARK: - voice-gateway HTTP Contract Reference
//
// Verified against `src/main.rs` and `src/ingress.rs`:
//
// 1. Health Check (`src/main.rs:308`, `src/main.rs:337-339`):
//    - Route: `GET /healthz`
//    - Auth: None required
//    - Response: HTTP 200 `text/plain` body `"ok"`
//    - Note: Container listens on `:8090`; `docker-compose.yml` maps host `127.0.0.1:8091 -> 8090`.
//    - Additional informational routes: `GET /` (service metadata JSON), `GET /v1/models` (requires auth),
//      `GET /v1/quota`.
//
// 2. Speech-to-Text (`src/main.rs:295`, `src/ingress.rs:248-282`):
//    - Route: `POST /v1/audio/transcriptions`
//    - Auth: `Authorization: Bearer <apiKey>` (optional when gateway has no `GATEWAY_API_KEY` or DB tokens)
//    - Body: `multipart/form-data` (max body `26 MiB`; Gemini inline channel cap `14 MiB`)
//      - `file`: 16 kHz mono 16-bit PCM WAV (`audio/wav`, filename e.g. `recording.wav`)
//      - `model`: optional (e.g. `"whisper-1"`, `"gemini-3.8-flash"`, `"asr-1.0"`, `"gpt-transcribe"`, `"mimo-v2.6-pro"`)
//      - `language`: optional (`"zh"`, `"en"`, `"ja"`; omitted when `SpeechLanguage.auto`)
//      - `prompt`: optional context/vocabulary hint from `AppSettings.effectiveSTTPrompt`
//    - Response: HTTP 200 JSON `{"text": "..."}` + optional header `x-voice-provider`
//    - Error JSON: `{"error": {"message": "...", "type": "invalid_request_error"}}`
//
// 3. Realtime WebSocket Proxy (`GET /v1/realtime`):
//    - Route: `ws(s)://{baseURL}/v1/realtime?intent=transcription`
//    - Auth: `Authorization: Bearer <apiKey>` (also supports `x-goog-api-key`, `api-key`, `?key=`,
//      or `Sec-WebSocket-Protocol: openai-insecure-api-key.<apiKey>`)
//    - Protocol: Bidirectional OpenAI Realtime JSON events (`session.update`,
//      `input_audio_buffer.append` with 24 kHz mono PCM16 LE base64 audio frames,
//      `input_audio_buffer.commit`, transcription delta/completed events).
//
// 4. Optional External LLM Rewrite (`LLMRewriteClientProtocol`):
//    - `voice-gateway` itself does NOT expose a text-only rewrite endpoint; `/v1/chat/completions`
//      is dedicated to audio I/O. Therefore LLM post-processing targets an external OpenAI-compatible
//      `POST {llmBaseURL}/chat/completions` endpoint configured by the user.

// MARK: - IO Service Protocols (`Sources/IO/`, owned by mac-io-engine)

/// Captures microphone audio, emits live waveform level frames & 24 kHz PCM16 chunks,
/// and encodes a complete 16 kHz mono 16-bit PCM WAV payload on stop.
protocol AudioRecordingServicing: Sendable {
    /// Broadcast stream of live RMS & frequency-band meter frames emitted during active recording.
    var audioLevelStream: AsyncStream<AudioLevelFrame> { get }

    /// Stream of 24 kHz mono signed 16-bit LE PCM chunks emitted live during active recording
    /// for Realtime WebSocket streaming.
    var pcmChunkStream: AsyncStream<AudioPCMChunk> { get }

    /// Optional diagnostic description of the most recently started capture path (e.g. "直通预热/48kHz").
    var lastCapturePathDescription: String { get }

    /// Optional segmented timing and device diagnostic summary from the most recent start attempt.
    var lastStartDiagnosticsSummary: String { get }

    /// Optional capture callback/frame/error diagnostic summary from the most recent stop attempt.
    var lastStopDiagnosticsSummary: String { get }

    /// Device-aware trailing capture grace window to wait before stopping audio capture on key release.
    var recommendedStopTailDelay: TimeInterval { get }

    /// Whether active media playback should finish fading/pausing before starting microphone capture
    /// (for example, an un-prewarmed Bluetooth headset that would otherwise switch from A2DP to HFP mid-playback).
    func prefersMediaPauseBeforeStart(deviceUID: String?) -> Bool

    /// Lists available audio input devices and marks the system default input.
    func availableInputDevices() async -> [AudioDeviceInfo]

    /// Starts capturing audio from `deviceUID` (or system default when `nil`).
    func startRecording(deviceUID: String?) async throws

    /// Stops capture and returns the encoded 16 kHz mono 16-bit PCM WAV payload.
    func stopRecording() async throws -> RecordingResult

    /// Aborts active capture and discards buffered audio without throwing.
    func cancelRecording() async
}

extension AudioRecordingServicing {
    var lastCapturePathDescription: String { "" }
    var lastStartDiagnosticsSummary: String { "" }
    var lastStopDiagnosticsSummary: String { "" }
    var recommendedStopTailDelay: TimeInterval { 0 }
    func prefersMediaPauseBeforeStart(deviceUID _: String?) -> Bool { false }
}

/// Monitors global Fn/Globe hold-to-talk, double-tap hands-free lock, Esc cancel, and fallback shortcuts.
protocol HotkeyMonitoringServicing: Sendable {
    /// Stream of semantic push-to-talk events delivered to the app coordinator.
    var eventStream: AsyncStream<HotkeyEvent> { get }

    /// Installs the global event tap / hotkey monitor. Throws if required permissions are missing.
    func start() async throws

    /// Tears down active event taps and resets transient key state.
    func stop() async

    /// Applies updated hotkey preferences without recreating consumers of `eventStream`.
    func updateConfiguration(_ settings: AppSettings) async

    /// Checks Microphone, Accessibility, and Input Monitoring permission status.
    func currentPermissions() async -> PermissionSnapshot
}

/// Inserts transcribed text at the active cursor via pasteboard + synthetic `Cmd+V`,
/// falling back cleanly to `.copiedOnly(reason:)` when Accessibility is absent or target is secure.
protocol PasteControlling: Sendable {
    func deliver(text: String, restoreClipboard: Bool) async -> DeliveryOutcome
}

/// Automatically pauses active media playback while dictation is recording and resumes it afterwards.
protocol MediaPlaybackControlling: Sendable {
    /// Checks whether non-excluded media is actively producing audio output and fades/pauses it.
    /// When `waitForSilence` is `true`, awaits fade-out / pause confirmation before returning;
    /// otherwise starts fade-out in the background so dictation capture can start immediately.
    /// Returns `false` if no pausable media was playing or playback ownership is already held.
    func pauseIfPlaying(waitForSilence: Bool) async -> Bool

    /// Schedules an explicit idempotent resume/play command (with smooth fade-in when available)
    /// after `delayMs` when this controller paused playback for the finished dictation session.
    func resumeIfPaused(afterDelayMilliseconds delayMs: UInt64) async

    /// Cancels any pending auto-resume and restores attenuated volume without sending transport commands.
    func cancelPendingResume() async

    /// Synchronously restores any temporarily attenuated output volume during app termination.
    nonisolated func shutdownSynchronously()
}

extension MediaPlaybackControlling {
    func pauseIfPlaying() async -> Bool {
        await pauseIfPlaying(waitForSilence: true)
    }

    nonisolated func shutdownSynchronously() {}
}

/// Default no-op implementation used on platforms or test harnesses without system media control.
struct NoopMediaPlaybackController: MediaPlaybackControlling {
    func pauseIfPlaying(waitForSilence _: Bool) async -> Bool { false }
    func resumeIfPaused(afterDelayMilliseconds _: UInt64) async {}
    func cancelPendingResume() async {}
}

// MARK: - Network Service Protocols (`Sources/Network/`, owned by gateway-client)

/// Client for `voice-gateway` health probing (`GET /healthz`) and STT (`POST /v1/audio/transcriptions`).
protocol VoiceGatewayClientProtocol: Sendable {
    func transcribe(wavData: Data, settings: AppSettings, apiKey: String?) async throws -> STTResult
    func testConnection(baseURL: String, apiKey: String?) async -> GatewayHealthResult
}

/// State of a Realtime session's accumulator, read right after the stop trigger.
/// Feeds `committed`, `uncommittedBytesAtStop`, `currentSegmentCharsAtStop`,
/// `completedBeforeStop`, `lastCompletedLeadMs`, and `events` in `PipelineTiming`.
/// Uses primitive fields only because `VoiceInputKeyboard` compiles this file without `PipelineTiming.swift`.
struct RealtimeTimingSnapshot: Sendable, Equatable {
    /// What `beginFinalizing().shouldCommit` will be: uncommitted audio is at or over the commit threshold.
    var committed: Bool
    var uncommittedBytes: Int
    var currentSegmentChars: Int
    var speechStartedEventCount: Int
    var speechStoppedEventCount: Int
    var deltaEventCount: Int
    var completedEventCount: Int
    var failedEventCount: Int
    /// True when at least one `transcription.completed` arrived before this snapshot.
    var hasCompletedSegment: Bool
    var lastCompletedInstant: ContinuousClock.Instant?

    init(
        committed: Bool,
        uncommittedBytes: Int,
        currentSegmentChars: Int,
        completedEventCount: Int,
        hasCompletedSegment: Bool,
        speechStartedEventCount: Int = 0,
        speechStoppedEventCount: Int = 0,
        deltaEventCount: Int = 0,
        failedEventCount: Int = 0,
        lastCompletedInstant: ContinuousClock.Instant? = nil
    ) {
        self.committed = committed
        self.uncommittedBytes = uncommittedBytes
        self.currentSegmentChars = currentSegmentChars
        self.speechStartedEventCount = speechStartedEventCount
        self.speechStoppedEventCount = speechStoppedEventCount
        self.deltaEventCount = deltaEventCount
        self.completedEventCount = completedEventCount
        self.failedEventCount = failedEventCount
        self.hasCompletedSegment = hasCompletedSegment
        self.lastCompletedInstant = lastCompletedInstant
    }
}

/// Active bidirectional Realtime WebSocket transcription session.
protocol RealtimeTranscriptionSessionProtocol: Sendable {
    /// Incremental connection, delta, replacement, completion, and error events.
    var events: AsyncStream<RealtimeTranscriptEvent> { get }

    /// Accumulator state for pipeline timing; only read while `pipelineTimingExport` is on.
    var timingSnapshot: RealtimeTimingSnapshot { get async }

    /// Appends a 24 kHz mono signed 16-bit LE PCM audio frame to the Realtime input buffer.
    func sendAudioChunk(_ pcm16Data: Data) async throws

    /// Commits buffered audio, triggers final transcription completion, and returns the final transcript.
    func commitAndFinish() async throws -> String

    /// Cancels and closes the Realtime session cleanly.
    func cancel() async
}

extension RealtimeTranscriptionSessionProtocol {
    /// Sessions that do not track accumulator state report an empty snapshot.
    var timingSnapshot: RealtimeTimingSnapshot {
        RealtimeTimingSnapshot(committed: false, uncommittedBytes: 0, currentSegmentChars: 0, completedEventCount: 0, hasCompletedSegment: false)
    }
}

/// Factory/client for opening `GET /v1/realtime` streaming transcription sessions.
protocol RealtimeTranscriptionClientProtocol: Sendable {
    func openSession(settings: AppSettings, apiKey: String?) async throws -> any RealtimeTranscriptionSessionProtocol
}

/// Client for optional external OpenAI-compatible `/v1/chat/completions` post-processing.
protocol LLMRewriteClientProtocol: Sendable {
    func rewrite(text: String, settings: AppSettings, apiKey: String?) async throws -> String
    func testConnection(settings: AppSettings, apiKey: String?) async throws -> String
}

// MARK: - Storage Service Protocols (`Sources/Storage/`, owned by gateway-client)

/// Secure Keychain storage for `SecretKeyKind` credentials.
protocol KeychainStoring: Sendable {
    func read(key: SecretKeyKind) throws -> String?
    func save(_ value: String, for key: SecretKeyKind) throws
    func delete(key: SecretKeyKind) throws
}

/// Non-secret preferences persistence (e.g. `UserDefaults`).
protocol SettingsStoring: Sendable {
    func load() -> AppSettings
    func save(_ settings: AppSettings)
}

/// Persistent dictation history store (e.g. JSON file in Application Support).
protocol HistoryStoring: Sendable {
    func loadEntries() async throws -> [TranscriptEntry]
    func append(_ entry: TranscriptEntry) async throws
    func delete(id: UUID) async throws
    func clearAll() async throws
}

// MARK: - App Update Protocol (`Sources/Network/`, owned by gateway-client)

/// Checks GitHub Releases for newer `VoiceInput` DMG builds and installs them atomically.
protocol AppUpdateServicing: Sendable {
    var currentVersionString: String { get }

    /// Fetches releases and returns the newest release strictly greater than `currentVersionString`,
    /// or `nil` when already on the latest version.
    func checkLatestRelease() async throws -> AppUpdateRelease?

    /// Downloads the DMG, verifies SHA-256 & code signature, stages the replacement `.app`,
    /// and schedules an atomic swap + relaunch after the caller terminates.
    func downloadAndInstall(
        release: AppUpdateRelease,
        onProgress: @escaping @Sendable (Double) -> Void,
        onStage: @escaping @Sendable (String) -> Void
    ) async throws
}

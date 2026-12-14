import Foundation
import Observation
import ServiceManagement

/// Central state machine and coordinator for `VoiceInput`.
/// Depends exclusively on `Sources/Shared/` protocols so all UI flows are 100% mock-testable.
@Observable
@MainActor
final class AppCoordinator {
    // MARK: - Observable State

    var settings: AppSettings {
        didSet {
            guard !isBootstrapping, settings != oldValue else { return }
            handleSettingsDidChange(from: oldValue, to: settings)
        }
    }

    var hudState: HUDState = .idle
    var audioLevels: [Float] = Array(repeating: 0, count: 9)
    var recordingDuration: TimeInterval = 0
    var permissions: PermissionSnapshot = PermissionSnapshot()
    var gatewayHealth: GatewayHealthResult?
    var isTestingGateway: Bool = false
    var isTestingLLM: Bool = false
    var llmTestResult: String?
    var history: [TranscriptEntry] = []
    var availableDevices: [AudioDeviceInfo] = []
    var hotkeyEngineRunning: Bool = false
    private(set) var diagnosticLogs: [String] = []
    var updateState: AppUpdateState = .idle
    var currentAppVersion: String

    var gatewayAPIKey: String {
        didSet {
            guard !isBootstrapping, gatewayAPIKey != oldValue else { return }
            persistSecret(gatewayAPIKey, kind: .gatewayAPIKey)
        }
    }

    var llmAPIKey: String {
        didSet {
            guard !isBootstrapping, llmAPIKey != oldValue else { return }
            persistSecret(llmAPIKey, kind: .llmAPIKey)
        }
    }

    /// Active sidebar tab in `SettingsWindowView`.
    var selectedSettingsTab: SettingsTab = .general

    /// Disables auto-dismiss timers and live hotkey engine startup during deterministic previews.
    var isPreviewMode: Bool = false

    /// Indicates whether the current Realtime WebSocket session has reported `.connected`.
    private(set) var isRealtimeConnected: Bool = false

    // MARK: - Dependencies

    private let audioService: any AudioRecordingServicing
    private let hotkeyService: any HotkeyMonitoringServicing
    private let pasteController: any PasteControlling
    private let gatewayClient: any VoiceGatewayClientProtocol
    private let realtimeClient: any RealtimeTranscriptionClientProtocol
    private let llmClient: any LLMRewriteClientProtocol
    private let keychain: any KeychainStoring
    private let settingsStore: any SettingsStoring
    private let historyStore: any HistoryStoring
    private let updateService: (any AppUpdateServicing)?
    private let onTerminateForUpdate: (@MainActor () -> Void)?
    let airband: AirbandController
    private let mediaController: any MediaPlaybackControlling

    private let onSoundStart: (@Sendable () -> Void)?
    private let onSoundStop: (@Sendable () -> Void)?
    private let onSoundSuccess: (@Sendable () -> Void)?
    private let onSoundError: (@Sendable () -> Void)?

    private let requestMicClosure: (@Sendable () async -> Bool)?
    private let requestAccessibilityClosure: (@Sendable () -> Void)?
    private let requestInputMonitoringClosure: (@Sendable () -> Void)?
    private let openSystemSettingsClosure: (@Sendable (PermissionKind) -> Void)?

    // MARK: - Runtime Tasks & Transient Buffers

    private var isBootstrapping = true
    private var hotkeyEventsTask: Task<Void, Never>?
    private var levelStreamTask: Task<Void, Never>?
    private var pcmForwardTask: Task<Void, Never>?
    private var realtimeConnectTask: Task<Void, Never>?
    private var realtimeEventsTask: Task<Void, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var autoUpdateCheckTask: Task<Void, Never>?
    private var lastAvailableRelease: AppUpdateRelease?

    private var activeRealtimeSession: (any RealtimeTranscriptionSessionProtocol)?
    private var pendingPCMChunks: [Data] = []
    private var realtimeLiveText: String = ""
    private var realtimeFailureReason: String?

    /// Last captured recording payload retained in memory for one-tap retry on transient failures.
    private(set) var lastRetryAudio: RecordingResult?

    // MARK: - Init

    init(
        audioService: any AudioRecordingServicing,
        hotkeyService: any HotkeyMonitoringServicing,
        pasteController: any PasteControlling,
        gatewayClient: any VoiceGatewayClientProtocol,
        realtimeClient: any RealtimeTranscriptionClientProtocol,
        llmClient: any LLMRewriteClientProtocol,
        keychain: any KeychainStoring,
        settingsStore: any SettingsStoring,
        historyStore: any HistoryStoring,
        airband: AirbandController = .makeInactive(),
        mediaController: any MediaPlaybackControlling = NoopMediaPlaybackController(),
        updateService: (any AppUpdateServicing)? = nil,
        onTerminateForUpdate: (@MainActor () -> Void)? = nil,
        onSoundStart: (@Sendable () -> Void)? = nil,
        onSoundStop: (@Sendable () -> Void)? = nil,
        onSoundSuccess: (@Sendable () -> Void)? = nil,
        onSoundError: (@Sendable () -> Void)? = nil,
        requestMic: (@Sendable () async -> Bool)? = nil,
        requestAccessibility: (@Sendable () -> Void)? = nil,
        requestInputMonitoring: (@Sendable () -> Void)? = nil,
        openSystemSettings: (@Sendable (PermissionKind) -> Void)? = nil
    ) {
        self.audioService = audioService
        self.hotkeyService = hotkeyService
        self.pasteController = pasteController
        self.gatewayClient = gatewayClient
        self.realtimeClient = realtimeClient
        self.llmClient = llmClient
        self.keychain = keychain
        self.settingsStore = settingsStore
        self.historyStore = historyStore
        self.airband = airband
        self.mediaController = mediaController
        self.updateService = updateService
        self.onTerminateForUpdate = onTerminateForUpdate
        self.currentAppVersion = updateService?.currentVersionString
            ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? "0.1.0"

        self.onSoundStart = onSoundStart
        self.onSoundStop = onSoundStop
        self.onSoundSuccess = onSoundSuccess
        self.onSoundError = onSoundError
        self.requestMicClosure = requestMic
        self.requestAccessibilityClosure = requestAccessibility
        self.requestInputMonitoringClosure = requestInputMonitoring
        self.openSystemSettingsClosure = openSystemSettings

        self.settings = settingsStore.load()
        self.gatewayAPIKey = (try? keychain.read(key: .gatewayAPIKey)) ?? ""
        self.llmAPIKey = (try? keychain.read(key: .llmAPIKey)) ?? ""
        self.isBootstrapping = false

        airband.applySettings(self.settings)
        airband.onAutoEnabled = { [weak self] in
            guard let self, !self.settings.airbandEnabled else { return }
            self.settings.airbandEnabled = true
        }
        airband.onHeadsetsChanged = { [weak self] in
            guard let self, !self.isPreviewMode else { return }
            Task { await self.refreshDevices() }
        }
    }

    // MARK: - Lifecycle

    func start(probeGateway: Bool = false) async {
        await reloadHistory()
        await refreshDevices()
        await refreshPermissions()

        guard !isPreviewMode else { return }

        logEvent("应用启动（v\(currentAppVersion), PID=\(ProcessInfo.processInfo.processIdentifier)）")
        startListeningForHotkeys()
        await startHotkeyEngineIfPossible()

        if probeGateway {
            await testGatewayConnection()
        }

        if settings.autoCheckForUpdates, updateService != nil {
            autoUpdateCheckTask?.cancel()
            autoUpdateCheckTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                await self.checkForUpdates(userInitiated: false)
            }
        }
    }

    func shutdown() {
        hotkeyEventsTask?.cancel()
        hotkeyEventsTask = nil
        autoUpdateCheckTask?.cancel()
        autoUpdateCheckTask = nil
        updateTask?.cancel()
        updateTask = nil
        cancelActiveRecordingTasks()
        autoDismissTask?.cancel()
        autoDismissTask = nil
        let controller = mediaController
        Task { await controller.cancelPendingResume() }
    }

    func shutdownForTermination() {
        shutdown()
        mediaController.shutdownSynchronously()
        airband.shutdownForTermination()
    }

    // MARK: - Hotkey & Manual Dictation Actions

    func handleHotkeyEvent(_ event: HotkeyEvent) async {
        logEvent("热键事件: \(Self.describeHotkeyEvent(event))（当前状态: \(Self.describeHUDState(hudState))）")
        switch event {
        case .holdStarted:
            guard canStartNewRecording else { return }
            await beginRecording(locked: false)

        case .holdEnded:
            if case .recording(let locked, _, _) = hudState, !locked {
                await finishRecordingAndDeliver()
            }

        case .handsFreeToggled:
            switch hudState {
            case .recording(let locked, _, _):
                if locked {
                    await finishRecordingAndDeliver()
                }
            case .idle, .success, .error:
                await beginRecording(locked: true)
            case .transcribing, .polishing:
                break
            }

        case .cancelPressed:
            switch hudState {
            case .recording:
                await cancelRecording()
            case .error, .success:
                dismissHUD()
            case .idle, .transcribing, .polishing:
                break
            }
        }
    }

    func startManualRecording() async {
        guard canStartNewRecording else { return }
        await beginRecording(locked: true)
    }

    func stopManualRecording() async {
        guard case .recording = hudState else { return }
        await finishRecordingAndDeliver()
    }

    func cancelRecording() async {
        logEvent("取消录音")
        autoDismissTask?.cancel()
        autoDismissTask = nil
        await teardownRealtimeSession()
        cancelActiveRecordingTasks()
        await audioService.cancelRecording()
        airband.endRecordingSession()
        await mediaController.resumeIfPaused(afterDelayMilliseconds: 50)
        resetLiveMeters()
        hudState = .idle
    }

    func retryLastFailed() async {
        guard let cached = lastRetryAudio else { return }
        switch hudState {
        case .idle, .error, .success:
            break
        case .recording, .transcribing, .polishing:
            return
        }

        autoDismissTask?.cancel()
        autoDismissTask = nil
        hudState = .transcribing

        await transcribePolishAndDeliver(
            recording: cached,
            mode: .batchHTTP,
            sttModel: settings.sttModel,
            wsSession: nil
        )
    }

    func dismissHUD() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        if case .recording = hudState {
            Task { await cancelRecording() }
            return
        }
        hudState = .idle
    }

    // MARK: - Recording & Pipeline Internals

    private var canStartNewRecording: Bool {
        switch hudState {
        case .idle, .success, .error:
            return true
        case .recording, .transcribing, .polishing:
            return false
        }
    }

    private func beginRecording(locked: Bool) async {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        await teardownRealtimeSession()
        cancelActiveRecordingTasks()
        resetLiveMeters()

        airband.beginRecordingSession()
        if settings.autoPauseMediaWhileRecording {
            let mustWaitForMediaPause = audioService.prefersMediaPauseBeforeStart(deviceUID: settings.selectedInputDeviceUID)
            let pauseBeginUptime = ProcessInfo.processInfo.systemUptime
            let pausedMedia = await mediaController.pauseIfPlaying(waitForSilence: mustWaitForMediaPause)
            if pausedMedia {
                let pauseWaitMs = Int(((ProcessInfo.processInfo.systemUptime - pauseBeginUptime) * 1000).rounded())
                if mustWaitForMediaPause {
                    logEvent("已自动暂停媒体播放（等待 \(pauseWaitMs)ms）")
                } else {
                    logEvent("已触发媒体淡出暂停（\(pauseWaitMs)ms）")
                }
            }
        } else {
            await mediaController.cancelPendingResume()
        }

        let startBeginUptime = ProcessInfo.processInfo.systemUptime
        do {
            try await audioService.startRecording(deviceUID: settings.selectedInputDeviceUID)
        } catch {
            airband.endRecordingSession()
            await mediaController.resumeIfPaused(afterDelayMilliseconds: 50)
            logEvent("启动录音失败: \(error.localizedDescription)")
            if settings.playSoundEffects { onSoundError?() }
            hudState = .error(message: error.localizedDescription, canRetry: false)
            return
        }

        let startElapsedMs = Int(((ProcessInfo.processInfo.systemUptime - startBeginUptime) * 1000).rounded())
        let startedAt = Date()
        hudState = .recording(locked: locked, startedAt: startedAt, liveTranscript: "")
        let capturePath = audioService.lastCapturePathDescription
        let pathSegment = capturePath.isEmpty ? "" : ", 路径=\(capturePath)"
        logEvent("开始录音（mode=\(settings.transcriptionMode.rawValue), locked=\(locked)\(pathSegment), 启动=\(startElapsedMs)ms）")
        if settings.playSoundEffects { onSoundStart?() }

        startLevelStreamMonitor()

        if settings.transcriptionMode == .realtimeWS {
            startRealtimeStreamingPipeline()
        }
    }

    private func finishRecordingAndDeliver() async {
        guard case .recording = hudState else { return }
        let activeMode = settings.transcriptionMode
        let sttModel = activeMode == .realtimeWS
            ? RealtimeTranscriptionClient.resolvedTranscriptionModel(from: settings.realtimeModel)
            : settings.sttModel

        hudState = .transcribing
        if settings.playSoundEffects { onSoundStop?() }

        levelStreamTask?.cancel()
        levelStreamTask = nil

        let tailDelay = max(0, audioService.recommendedStopTailDelay)
        let tailDelayMs = Int((tailDelay * 1000).rounded())
        if tailDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(tailDelayMs))
            if Task.isCancelled {
                pcmForwardTask?.cancel()
                pcmForwardTask = nil
                await teardownRealtimeSession()
                await audioService.cancelRecording()
                airband.endRecordingSession()
                await mediaController.resumeIfPaused(afterDelayMilliseconds: 50)
                resetLiveMeters()
                return
            }
        }

        let resumeDelay: UInt64 = settings.playSoundEffects ? 200 : 50
        let recording: RecordingResult
        do {
            // Stop first so AudioRecordingService flushes any trailing 24 kHz chunk into pcmChunkStream.
            recording = try await audioService.stopRecording()
            airband.endRecordingSession()
            await mediaController.resumeIfPaused(afterDelayMilliseconds: resumeDelay)
            let tailSegment = tailDelayMs > 0 ? ", 尾采=\(tailDelayMs)ms" : ""
            logEvent("结束录音: \(String(format: "%.2fs", recording.duration)), \(recording.byteCount) B\(tailSegment)")
        } catch {
            airband.endRecordingSession()
            await mediaController.resumeIfPaused(afterDelayMilliseconds: resumeDelay)
            logEvent("停止录音失败: \(error.localizedDescription)")
            pcmForwardTask?.cancel()
            pcmForwardTask = nil
            await teardownRealtimeSession()
            resetLiveMeters()
            if settings.playSoundEffects { onSoundError?() }
            hudState = .error(message: error.localizedDescription, canRetry: false)
            return
        }

        // Ensure any in-flight WS open handshake completes and drains pendingPCMChunks before flushing tail.
        if let connectTask = realtimeConnectTask {
            _ = await connectTask.value
            realtimeConnectTask = nil
        }

        if activeMode == .realtimeWS {
            // Allow pcmForwardTask to drain the trailing 24 kHz chunk emitted by stopRecording().
            for _ in 0..<3 {
                await Task.yield()
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        pcmForwardTask?.cancel()
        pcmForwardTask = nil

        if let session = activeRealtimeSession, !pendingPCMChunks.isEmpty {
            let trailing = pendingPCMChunks
            pendingPCMChunks.removeAll()
            for data in trailing {
                try? await session.sendAudioChunk(data)
            }
        }

        resetLiveMeters()
        lastRetryAudio = recording

        let wsSession = activeRealtimeSession
        activeRealtimeSession = nil

        await transcribePolishAndDeliver(
            recording: recording,
            mode: activeMode,
            sttModel: sttModel,
            wsSession: wsSession
        )
    }

    private func transcribePolishAndDeliver(
        recording: RecordingResult,
        mode: TranscriptionMode,
        sttModel: String,
        wsSession: (any RealtimeTranscriptionSessionProtocol)?
    ) async {
        do {
            let (rawText, provider, effectiveMode, effectiveModel) = try await resolveTranscript(
                recording: recording,
                mode: mode,
                sttModel: sttModel,
                wsSession: wsSession
            )

            var finalText = rawText
            var polishedText: String?
            var wasPolished = false

            if settings.enableLLMRewrite {
                hudState = .polishing
                do {
                    let rewritten = try await llmClient.rewrite(
                        text: rawText,
                        settings: settings,
                        apiKey: normalizedKey(llmAPIKey)
                    )
                    let trimmed = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        polishedText = trimmed
                        finalText = trimmed
                        wasPolished = true
                    }
                } catch {
                    logEvent("LLM 润色失败，保留原文: \(error.localizedDescription)")
                    // Graceful fallback: keep raw STT text so dictation is never lost.
                }
            }

            let delivery = await pasteController.deliver(
                text: finalText,
                restoreClipboard: settings.restoreClipboardAfterPaste
            )
            logEvent("文本输出（\(Self.describeDelivery(delivery))），长度 \(finalText.count) 字")

            let entry = TranscriptEntry(
                rawText: rawText,
                polishedText: polishedText,
                finalText: finalText,
                duration: recording.duration,
                provider: provider,
                sttModel: effectiveModel,
                mode: effectiveMode,
                wasPolished: wasPolished,
                deliveryOutcome: delivery
            )
            do {
                try await historyStore.append(entry)
            } catch {
                logEvent("历史保存失败: \(error.localizedDescription)")
            }
            await reloadHistory()

            if settings.playSoundEffects { onSoundSuccess?() }
            hudState = .success(result: delivery, preview: finalText)
            scheduleAutoDismiss()
        } catch {
            logEvent("转写流程失败: \(error.localizedDescription)")
            if settings.playSoundEffects { onSoundError?() }
            hudState = .error(
                message: error.localizedDescription,
                canRetry: lastRetryAudio != nil
            )
        }
    }

    private func resolveTranscript(
        recording: RecordingResult,
        mode: TranscriptionMode,
        sttModel: String,
        wsSession: (any RealtimeTranscriptionSessionProtocol)?
    ) async throws -> (text: String, provider: String?, mode: TranscriptionMode, model: String) {
        if mode == .realtimeWS {
            defer {
                realtimeEventsTask?.cancel()
                realtimeEventsTask = nil
                isRealtimeConnected = false
            }

            if let wsSession {
                do {
                    let wsText = try await wsSession.commitAndFinish()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !wsText.isEmpty {
                        logEvent("Realtime 完成（\(wsText.count) 字）")
                        return (wsText, "realtime", .realtimeWS, sttModel)
                    }
                } catch {
                    logEvent("Realtime 异常: \(error.localizedDescription)")
                    await wsSession.cancel()
                    if !settings.realtimeFallbackToHTTP {
                        throw error
                    }
                }
            }

            if settings.realtimeFallbackToHTTP {
                logEvent("Realtime 无结果，自动回退 HTTP STT（\(settings.sttModel)）")
                let fallback = try await gatewayClient.transcribe(
                    wavData: recording.wavData,
                    settings: settings,
                    apiKey: normalizedKey(gatewayAPIKey)
                )
                let cleaned = fallback.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { throw VoiceInputError.emptyTranscript }
                logEvent("HTTP 回退转写完成（provider=\(fallback.provider ?? "-"), \(fallback.latencyMs)ms）")
                return (cleaned, fallback.provider, .batchHTTP, settings.sttModel)
            }

            let detail = realtimeFailureReason ?? "Realtime 会话未返回转写文本"
            throw VoiceInputError.realtimeConnectionFailed(detail)
        }

        let result = try await gatewayClient.transcribe(
            wavData: recording.wavData,
            settings: settings,
            apiKey: normalizedKey(gatewayAPIKey)
        )
        let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw VoiceInputError.emptyTranscript }
        logEvent("HTTP 转写完成（provider=\(result.provider ?? "-"), \(result.latencyMs)ms）")
        return (cleaned, result.provider, .batchHTTP, sttModel)
    }

    // MARK: - Realtime & Audio Streams

    private func startLevelStreamMonitor() {
        let stream = audioService.audioLevelStream
        levelStreamTask = Task { @MainActor [weak self] in
            for await frame in stream {
                guard let self, !Task.isCancelled else { break }
                self.audioLevels = Self.normalizedBars(from: frame.bands)
                self.recordingDuration = frame.duration
            }
        }
    }

    private func startRealtimeStreamingPipeline() {
        pendingPCMChunks.removeAll()
        realtimeLiveText = ""
        realtimeFailureReason = nil
        isRealtimeConnected = false

        let pcmStream = audioService.pcmChunkStream
        pcmForwardTask = Task { @MainActor [weak self] in
            for await chunk in pcmStream {
                guard let self, !Task.isCancelled else { break }
                if let session = self.activeRealtimeSession {
                    try? await session.sendAudioChunk(chunk.pcm16Data)
                } else {
                    self.pendingPCMChunks.append(chunk.pcm16Data)
                }
            }
        }

        let capturedSettings = settings
        let capturedKey = normalizedKey(gatewayAPIKey)
        let client = realtimeClient

        realtimeConnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let session = try await client.openSession(settings: capturedSettings, apiKey: capturedKey)
                guard !Task.isCancelled, self.allowsRealtimeConnection else {
                    await session.cancel()
                    return
                }
                self.startRealtimeEventsMonitor(session: session)

                // Drain buffered chunks in FIFO order BEFORE exposing activeRealtimeSession
                // so pcmForwardTask cannot interleave newer chunks ahead of buffered ones.
                while !self.pendingPCMChunks.isEmpty {
                    guard !Task.isCancelled, self.allowsRealtimeConnection else {
                        await session.cancel()
                        return
                    }
                    let batch = self.pendingPCMChunks
                    self.pendingPCMChunks.removeAll()
                    for data in batch {
                        guard !Task.isCancelled else { break }
                        try? await session.sendAudioChunk(data)
                    }
                }

                guard !Task.isCancelled, self.allowsRealtimeConnection else {
                    await session.cancel()
                    return
                }
                self.activeRealtimeSession = session
            } catch {
                self.realtimeFailureReason = error.localizedDescription
            }
        }
    }

    private var allowsRealtimeConnection: Bool {
        switch hudState {
        case .recording, .transcribing:
            return true
        case .idle, .polishing, .success, .error:
            return false
        }
    }

    private func startRealtimeEventsMonitor(session: any RealtimeTranscriptionSessionProtocol) {
        let stream = session.events
        realtimeEventsTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                switch event {
                case .connected:
                    self.isRealtimeConnected = true

                case .delta(let delta):
                    self.realtimeLiveText += delta
                    self.updateLiveTranscriptInHUD(self.realtimeLiveText)

                case .partialReplace(let replacement):
                    self.realtimeLiveText = replacement
                    self.updateLiveTranscriptInHUD(replacement)

                case .completed(let finalText):
                    if !finalText.isEmpty {
                        self.realtimeLiveText = finalText
                        self.updateLiveTranscriptInHUD(finalText)
                    }

                case .error(let message):
                    self.realtimeFailureReason = message
                }
            }
        }
    }

    private func updateLiveTranscriptInHUD(_ text: String) {
        guard case .recording(let locked, let startedAt, _) = hudState else { return }
        hudState = .recording(locked: locked, startedAt: startedAt, liveTranscript: text)
    }

    private func teardownRealtimeSession() async {
        realtimeConnectTask?.cancel()
        realtimeConnectTask = nil
        realtimeEventsTask?.cancel()
        realtimeEventsTask = nil
        pendingPCMChunks.removeAll()
        realtimeLiveText = ""
        realtimeFailureReason = nil
        isRealtimeConnected = false

        if let session = activeRealtimeSession {
            activeRealtimeSession = nil
            await session.cancel()
        }
    }

    private func cancelActiveRecordingTasks() {
        levelStreamTask?.cancel()
        levelStreamTask = nil
        pcmForwardTask?.cancel()
        pcmForwardTask = nil
    }

    private func resetLiveMeters() {
        audioLevels = Array(repeating: 0, count: 9)
        recordingDuration = 0
    }

    private func scheduleAutoDismiss() {
        guard !isPreviewMode else { return }
        let delayMs: Int
        if case .success(let result, _) = hudState, case .pasted = result {
            delayMs = 750
        } else {
            delayMs = 1100
        }
        autoDismissTask?.cancel()
        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            if case .success = self.hudState {
                self.hudState = .idle
            }
        }
    }

    private func startListeningForHotkeys() {
        hotkeyEventsTask?.cancel()
        let stream = hotkeyService.eventStream
        hotkeyEventsTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await self.handleHotkeyEvent(event)
            }
        }
    }

    private func startHotkeyEngineIfPossible() async {
        do {
            try await hotkeyService.start()
            hotkeyEngineRunning = true
            logEvent("热键监听已启动")
        } catch {
            hotkeyEngineRunning = false
            logEvent("热键监听未启动: \(error.localizedDescription)")
        }
    }

    func clearDiagnosticLogs() {
        diagnosticLogs.removeAll()
    }

    private func logEvent(_ message: String) {
        let timestamp = Self.diagnosticTimestampFormatter.string(from: Date())
        diagnosticLogs.append("[\(timestamp)] \(message)")
        if diagnosticLogs.count > 40 {
            diagnosticLogs.removeFirst(diagnosticLogs.count - 40)
        }
    }

    private static let diagnosticTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static func describeHotkeyEvent(_ event: HotkeyEvent) -> String {
        switch event {
        case .holdStarted: return "holdStarted"
        case .holdEnded: return "holdEnded"
        case .handsFreeToggled: return "handsFreeToggled"
        case .cancelPressed: return "cancelPressed"
        }
    }

    private static func describeHUDState(_ state: HUDState) -> String {
        switch state {
        case .idle: return "idle"
        case .recording(let locked, _, _): return locked ? "recording(locked)" : "recording(hold)"
        case .transcribing: return "transcribing"
        case .polishing: return "polishing"
        case .success: return "success"
        case .error: return "error"
        }
    }

    private static func describeDelivery(_ outcome: DeliveryOutcome) -> String {
        switch outcome {
        case .pasted: return "已粘贴到光标"
        case .copiedOnly(let reason): return "仅复制: \(reason)"
        }
    }

    // MARK: - Diagnostics, Permissions, Devices & History

    func testGatewayConnection() async {
        isTestingGateway = true
        defer { isTestingGateway = false }
        let result = await gatewayClient.testConnection(
            baseURL: settings.gatewayBaseURL,
            apiKey: normalizedKey(gatewayAPIKey)
        )
        gatewayHealth = result
    }

    func testLLMConnection() async {
        isTestingLLM = true
        llmTestResult = nil
        defer { isTestingLLM = false }
        do {
            let output = try await llmClient.testConnection(
                settings: settings,
                apiKey: normalizedKey(llmAPIKey)
            )
            llmTestResult = output
        } catch {
            llmTestResult = "测试失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Software Updates

    func checkForUpdates(userInitiated: Bool) async {
        guard let updateService else {
            if userInitiated {
                updateState = .failed(message: "未配置更新服务。", releaseURL: nil)
            }
            return
        }

        switch updateState {
        case .checking, .downloading, .installing:
            return
        case .idle, .upToDate, .available, .failed:
            break
        }

        if userInitiated {
            updateState = .checking
        }

        do {
            if let release = try await updateService.checkLatestRelease() {
                lastAvailableRelease = release
                updateState = .available(release)
            } else {
                lastAvailableRelease = nil
                if userInitiated || updateState != .idle {
                    updateState = .upToDate(checkedAt: Date())
                }
            }
        } catch {
            if userInitiated {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                updateState = .failed(message: message, releaseURL: lastAvailableRelease?.htmlURL)
            }
        }
    }

    func installAvailableUpdate() {
        guard let updateService else { return }
        let release: AppUpdateRelease
        switch updateState {
        case .available(let available):
            release = available
        case .failed:
            if let cached = lastAvailableRelease {
                release = cached
            } else {
                Task { await checkForUpdates(userInitiated: true) }
                return
            }
        default:
            return
        }

        lastAvailableRelease = release
        updateState = .downloading(release: release, progress: 0)

        updateTask?.cancel()
        updateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await updateService.downloadAndInstall(
                    release: release,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if case .downloading = self.updateState {
                                self.updateState = .downloading(release: release, progress: progress)
                            }
                        }
                    },
                    onStage: { [weak self] stage in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.updateState = .installing(release: release, stage: stage)
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                self.onTerminateForUpdate?()
            } catch is CancellationError {
                self.updateState = .available(release)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                self.updateState = .failed(message: message, releaseURL: release.htmlURL)
            }
            self.updateTask = nil
        }
    }

    func cancelUpdateDownload() {
        updateTask?.cancel()
        updateTask = nil
        if let release = lastAvailableRelease {
            updateState = .available(release)
        } else {
            updateState = .idle
        }
    }

    func refreshPermissions() async {
        let snapshot = await hotkeyService.currentPermissions()
        permissions = snapshot
        airband.handleMicrophonePermissionUpdated()
        if snapshot.inputMonitoring && !hotkeyEngineRunning && !isPreviewMode {
            await startHotkeyEngineIfPossible()
        }
    }

    func requestMicrophonePermission() async {
        _ = await requestMicClosure?()
        await refreshPermissions()
    }

    func requestAccessibilityPermission() async {
        requestAccessibilityClosure?()
        try? await Task.sleep(for: .milliseconds(350))
        await refreshPermissions()
    }

    func requestInputMonitoringPermission() async {
        requestInputMonitoringClosure?()
        try? await Task.sleep(for: .milliseconds(350))
        await refreshPermissions()
    }

    func openSystemSettings(for kind: PermissionKind) {
        openSystemSettingsClosure?(kind)
    }

    func refreshDevices() async {
        availableDevices = await audioService.availableInputDevices()
    }

    func reloadHistory() async {
        if let entries = try? await historyStore.loadEntries() {
            history = entries
        }
    }

    func deleteHistoryEntry(id: UUID) async {
        try? await historyStore.delete(id: id)
        await reloadHistory()
    }

    func clearHistory() async {
        try? await historyStore.clearAll()
        history = []
    }

    // MARK: - Settings & Keychain Persistence

    private func handleSettingsDidChange(from oldValue: AppSettings, to newValue: AppSettings) {
        settingsStore.save(newValue)
        Task { await hotkeyService.updateConfiguration(newValue) }
        airband.applySettings(newValue)

        if newValue.launchAtLogin != oldValue.launchAtLogin {
            syncLaunchAtLogin(newValue.launchAtLogin)
        }
    }

    private func persistSecret(_ value: String, kind: SecretKeyKind) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try? keychain.delete(key: kind)
        } else {
            try? keychain.save(trimmed, for: kind)
        }
    }

    private func syncLaunchAtLogin(_ enabled: Bool) {
        guard !isPreviewMode,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            // Gracefully ignored in unsigned or development builds.
        }
    }

    private func normalizedKey(_ key: String) -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizedBars(from bands: [Float]) -> [Float] {
        let targetCount = 9
        if bands.count == targetCount {
            return bands.map { min(max($0, 0), 1) }
        }
        if bands.isEmpty {
            return Array(repeating: 0, count: targetCount)
        }
        return (0..<targetCount).map { idx in
            let sourceIdx = min(bands.count - 1, idx * bands.count / targetCount)
            return min(max(bands[sourceIdx], 0), 1)
        }
    }
}

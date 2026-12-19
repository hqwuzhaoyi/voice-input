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

    let startCooldownInterval: TimeInterval
    let failureCooldownInterval: TimeInterval
    let recordingStartTimeout: TimeInterval
    private let uptimeProvider: @Sendable () -> TimeInterval
    private let pipelineClock: any PipelineClock
    private let timingSink: JSONLineSink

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
    private var activeStartTask: Task<Void, Never>?
    private var activeOperationTask: Task<Void, Never>?
    private var lastAvailableRelease: AppUpdateRelease?

    private var startGeneration: UInt64 = 0
    private var activeAudioCaptureGeneration: UInt64?
    private var lastRecordingEndedUptime: TimeInterval?
    private var lastFailureUptime: TimeInterval?

    private var activeRealtimeSession: (any RealtimeTranscriptionSessionProtocol)?
    private var pendingPCMChunks: [Data] = []
    private var realtimeLiveText: String = ""
    private var realtimeFailureReason: String?

    /// Last captured recording payload retained in memory for one-tap retry on transient failures.
    private(set) var lastRetryAudio: RecordingResult?

    /// Stop-to-insert timings for the dictation in flight, populated only while
    /// `settings.pipelineTimingExport` is on. Reset at every start trigger.
    private var timing: PipelineTimingRecording
    /// The in-flight dictation's finished audio, so a stop failure cannot report the previous one.
    private var timingAudio: (durationMs: Int, byteCount: Int)?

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
        openSystemSettings: (@Sendable (PermissionKind) -> Void)? = nil,
        startCooldownInterval: TimeInterval = 0.30,
        failureCooldownInterval: TimeInterval = 0.50,
        recordingStartTimeout: TimeInterval = 4.8,
        uptimeProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        pipelineClock: any PipelineClock = ContinuousPipelineClock(),
        timingSink: JSONLineSink? = nil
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
        self.startCooldownInterval = startCooldownInterval
        self.failureCooldownInterval = failureCooldownInterval
        self.recordingStartTimeout = recordingStartTimeout
        self.uptimeProvider = uptimeProvider
        self.pipelineClock = pipelineClock
        self.timingSink = timingSink ?? JSONLineSink(fileURL: DiagnosticsFiles.timingFile(in: DiagnosticsFiles.directory()))
        self.timing = PipelineTimingRecording(clock: pipelineClock)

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
        startGeneration &+= 1
        activeStartTask?.cancel()
        activeStartTask = nil
        activeOperationTask?.cancel()
        activeOperationTask = nil
        activeAudioCaptureGeneration = nil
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
        let task = dispatchHotkeyEvent(event)
        await task?.value
    }

    @discardableResult
    private func dispatchHotkeyEvent(_ event: HotkeyEvent) -> Task<Void, Never>? {
        logEvent("热键事件: \(Self.describeHotkeyEvent(event))（当前状态: \(Self.describeHUDState(hudState))）")
        switch event {
        case .holdStarted:
            if case .starting = hudState {
                logEvent("忽略热键 holdStarted：录音启动进行中")
                return nil
            }
            if activeStartTask != nil {
                logEvent("忽略热键 holdStarted：录音启动进行中")
                return nil
            }
            guard canStartNewRecording else { return nil }
            guard !checkStartCooldown(trigger: "holdStarted") else { return nil }
            return launchStartRecording(locked: false)

        case .holdEnded:
            if case .starting(let locked) = hudState, !locked {
                return cancelPendingStart(reason: "启动阶段松开热键")
            }
            if case .recording(let locked, _, _) = hudState, !locked {
                timing.markStopped()
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.finishRecordingAndDeliver()
                }
                activeOperationTask = task
                return task
            }
            return nil

        case .handsFreeToggled:
            switch hudState {
            case .starting(let locked):
                if locked {
                    return cancelPendingStart(reason: "启动阶段取消免提")
                }
                return nil
            case .recording(let locked, _, _):
                if locked {
                    timing.markStopped()
                    let task = Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.finishRecordingAndDeliver()
                    }
                    activeOperationTask = task
                    return task
                }
                return nil
            case .idle, .success, .error:
                guard activeStartTask == nil else {
                    logEvent("忽略热键 handsFreeToggled：录音启动进行中")
                    return nil
                }
                guard !checkStartCooldown(trigger: "handsFreeToggled") else { return nil }
                return launchStartRecording(locked: true)
            case .transcribing, .polishing:
                return nil
            }

        case .cancelPressed:
            switch hudState {
            case .starting:
                return cancelPendingStart(reason: "启动阶段按下 Esc 取消")
            case .recording:
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.cancelRecording()
                }
                activeOperationTask = task
                return task
            case .error, .success:
                dismissHUD()
                return nil
            case .idle, .transcribing, .polishing:
                return nil
            }
        }
    }

    func startManualRecording() async {
        guard canStartNewRecording else { return }
        guard !checkStartCooldown(trigger: "manualStart") else { return }
        let task = launchStartRecording(locked: true)
        await task.value
    }

    func stopManualRecording() async {
        switch hudState {
        case .recording:
            timing.markStopped()
            await finishRecordingAndDeliver()
        case .starting:
            let task = cancelPendingStart(reason: "手动取消启动")
            await task.value
        case .idle, .transcribing, .polishing, .success, .error:
            break
        }
    }

    func cancelRecording() async {
        if case .starting = hudState {
            let task = cancelPendingStart(reason: "取消启动")
            await task.value
            return
        }
        logEvent("取消录音")
        timing.markStopped()
        finishTiming(outcome: PipelineTiming.outcomeCancelled, failReason: "cancelled")
        startGeneration &+= 1
        activeStartTask?.cancel()
        activeStartTask = nil
        activeAudioCaptureGeneration = nil
        autoDismissTask?.cancel()
        autoDismissTask = nil
        await teardownRealtimeSession()
        cancelActiveRecordingTasks()
        await audioService.cancelRecording()
        airband.endRecordingSession()
        await mediaController.resumeIfPaused(afterDelayMilliseconds: 50)
        lastRecordingEndedUptime = uptimeProvider()
        resetLiveMeters()
        hudState = .idle
    }

    func retryLastFailed() async {
        guard let cached = lastRetryAudio else { return }
        switch hudState {
        case .idle, .error, .success:
            break
        case .starting, .recording, .transcribing, .polishing:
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
        switch hudState {
        case .starting, .recording:
            Task { await cancelRecording() }
            return
        case .idle, .transcribing, .polishing, .success, .error:
            hudState = .idle
        }
    }

    // MARK: - Recording & Pipeline Internals

    private var canStartNewRecording: Bool {
        if activeStartTask != nil {
            return false
        }
        switch hudState {
        case .idle, .success, .error:
            return true
        case .starting, .recording, .transcribing, .polishing:
            return false
        }
    }

    private func checkStartCooldown(trigger: String) -> Bool {
        let now = uptimeProvider()
        if failureCooldownInterval > 0,
           let failedAt = lastFailureUptime {
            let elapsed = now - failedAt
            if elapsed >= 0, elapsed < failureCooldownInterval {
                let elapsedMs = Int((elapsed * 1000).rounded())
                let limitMs = Int((failureCooldownInterval * 1000).rounded())
                logEvent("启动防抖命中（失败冷却中，距上次失败 \(elapsedMs)ms < \(limitMs)ms，忽略 \(trigger)）")
                return true
            }
        }
        if startCooldownInterval > 0,
           let endedAt = lastRecordingEndedUptime {
            let elapsed = now - endedAt
            if elapsed >= 0, elapsed < startCooldownInterval {
                let elapsedMs = Int((elapsed * 1000).rounded())
                let limitMs = Int((startCooldownInterval * 1000).rounded())
                logEvent("启动防抖命中（距上次停录 \(elapsedMs)ms < \(limitMs)ms，忽略 \(trigger)）")
                return true
            }
        }
        return false
    }

    private func launchStartRecording(locked: Bool) -> Task<Void, Never> {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        startGeneration &+= 1
        let gen = startGeneration
        hudState = .starting(locked: locked)
        if settings.pipelineTimingExport {
            timing.begin(stopTrigger: locked ? "doubleTap" : "hold")
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runStartRecording(locked: locked, generation: gen)
        }
        activeStartTask = task
        return task
    }

    private func cancelPendingStart(reason: String) -> Task<Void, Never> {
        logEvent("取消启动: \(reason)")
        startGeneration &+= 1
        let inFlightStart = activeStartTask
        activeStartTask = nil
        activeAudioCaptureGeneration = nil
        inFlightStart?.cancel()
        autoDismissTask?.cancel()
        autoDismissTask = nil
        resetLiveMeters()
        hudState = .idle
        lastRecordingEndedUptime = uptimeProvider()

        let cleanupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.teardownRealtimeSession()
            self.cancelActiveRecordingTasks()
            await self.audioService.cancelRecording()
            self.airband.endRecordingSession()
            await self.mediaController.resumeIfPaused(afterDelayMilliseconds: 50)
        }
        activeOperationTask = cleanupTask
        return cleanupTask
    }

    private func runStartRecording(locked: Bool, generation gen: UInt64) async {
        defer {
            if startGeneration == gen {
                activeStartTask = nil
            }
        }

        await teardownRealtimeSession()
        cancelActiveRecordingTasks()
        resetLiveMeters()

        guard startGeneration == gen, !Task.isCancelled else { return }

        airband.beginRecordingSession()
        if settings.autoPauseMediaWhileRecording {
            let mustWaitForMediaPause = audioService.prefersMediaPauseBeforeStart(deviceUID: settings.selectedInputDeviceUID)
            let pauseBeginUptime = uptimeProvider()
            let pausedMedia = await mediaController.pauseIfPlaying(waitForSilence: mustWaitForMediaPause)
            if pausedMedia {
                let pauseWaitMs = Int(((uptimeProvider() - pauseBeginUptime) * 1000).rounded())
                if mustWaitForMediaPause {
                    logEvent("已自动暂停媒体播放（等待 \(pauseWaitMs)ms）")
                } else {
                    logEvent("已触发媒体淡出暂停（\(pauseWaitMs)ms）")
                }
            }
        } else {
            await mediaController.cancelPendingResume()
        }

        guard startGeneration == gen, !Task.isCancelled else {
            airband.endRecordingSession()
            await mediaController.resumeIfPaused(afterDelayMilliseconds: 50)
            return
        }

        activeAudioCaptureGeneration = gen
        let startBeginUptime = uptimeProvider()
        let outcome = await awaitAudioStartWithTimeout(
            deviceUID: settings.selectedInputDeviceUID,
            generation: gen,
            timeout: recordingStartTimeout
        )

        guard startGeneration == gen, !Task.isCancelled else {
            if activeAudioCaptureGeneration == gen {
                activeAudioCaptureGeneration = nil
            }
            return
        }

        switch outcome {
        case .finished:
            let startElapsedMs = Int(((uptimeProvider() - startBeginUptime) * 1000).rounded())
            timing.markRecordingStarted()
            let startedAt = Date()
            hudState = .recording(locked: locked, startedAt: startedAt, liveTranscript: "")
            let capturePath = audioService.lastCapturePathDescription
            let pathSegment = capturePath.isEmpty ? "" : ", 路径=\(capturePath)"
            let startDiag = audioService.lastStartDiagnosticsSummary
            let diagSegment = startDiag.isEmpty ? "" : ", \(startDiag)"
            logEvent("开始录音（mode=\(settings.transcriptionMode.rawValue), locked=\(locked)\(pathSegment), 启动=\(startElapsedMs)ms\(diagSegment)）")
            if settings.playSoundEffects { onSoundStart?() }

            startLevelStreamMonitor()

            if settings.transcriptionMode == .realtimeWS {
                startRealtimeStreamingPipeline()
            }

        case .failed(let error):
            if activeAudioCaptureGeneration == gen {
                activeAudioCaptureGeneration = nil
            }
            lastFailureUptime = uptimeProvider()
            airband.endRecordingSession()
            await mediaController.resumeIfPaused(afterDelayMilliseconds: 50)
            let startDiag = audioService.lastStartDiagnosticsSummary
            let diagSegment = startDiag.isEmpty ? "" : "（\(startDiag)）"
            logEvent("启动录音失败: \(error.localizedDescription)\(diagSegment)")
            if settings.playSoundEffects { onSoundError?() }
            hudState = .error(message: error.localizedDescription, canRetry: false)
            timing.discard()

        case .timedOut:
            startGeneration &+= 1
            activeStartTask = nil
            if activeAudioCaptureGeneration == gen {
                activeAudioCaptureGeneration = nil
            }
            lastFailureUptime = uptimeProvider()
            airband.endRecordingSession()
            let timeoutMs = Int((recordingStartTimeout * 1000).rounded())
            logEvent("启动录音超时（>\(timeoutMs)ms），已中止启动并自动清理")
            if settings.playSoundEffects { onSoundError?() }
            hudState = .error(message: "麦克风启动超时，请检查音频/蓝牙设备连接后重试。", canRetry: false)
            timing.discard()

            let audio = audioService
            let media = mediaController
            Task { @MainActor in
                await audio.cancelRecording()
                await media.resumeIfPaused(afterDelayMilliseconds: 50)
            }

        case .cancelled:
            if activeAudioCaptureGeneration == gen {
                activeAudioCaptureGeneration = nil
            }
        }
    }

    private func awaitAudioStartWithTimeout(
        deviceUID: String?,
        generation gen: UInt64,
        timeout: TimeInterval
    ) async -> StartRaceOutcome {
        guard !Task.isCancelled else { return .cancelled }

        let box = StartContinuationBox()
        let audio = audioService

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.store(continuation)

                let timeoutTask: Task<Void, Never>?
                if timeout > 0 {
                    timeoutTask = Task {
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        _ = box.tryResolve(with: .timedOut)
                    }
                } else {
                    timeoutTask = nil
                }

                Task { @MainActor [weak self] in
                    do {
                        try await audio.startRecording(deviceUID: deviceUID)
                        timeoutTask?.cancel()
                        if !box.tryResolve(with: .finished) {
                            await self?.cleanupStaleAudioStart(fromGeneration: gen)
                        }
                    } catch {
                        timeoutTask?.cancel()
                        if !box.tryResolve(with: .failed(error)) {
                            await self?.cleanupStaleAudioStart(fromGeneration: gen)
                        }
                    }
                }
            }
        } onCancel: {
            _ = box.tryResolve(with: .cancelled)
        }
    }

    private func cleanupStaleAudioStart(fromGeneration gen: UInt64) async {
        guard activeAudioCaptureGeneration == nil || activeAudioCaptureGeneration == gen else {
            return
        }
        if activeAudioCaptureGeneration == gen {
            activeAudioCaptureGeneration = nil
        }
        await audioService.cancelRecording()
        airband.endRecordingSession()
        await mediaController.resumeIfPaused(afterDelayMilliseconds: 50)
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
            timing.markAudioSettled()
            timingAudio = (durationMs: Int((recording.duration * 1000).rounded()), byteCount: recording.byteCount)
            activeAudioCaptureGeneration = nil
            lastRecordingEndedUptime = uptimeProvider()
            airband.endRecordingSession()
            await mediaController.resumeIfPaused(afterDelayMilliseconds: resumeDelay)
            let tailSegment = tailDelayMs > 0 ? ", 尾采=\(tailDelayMs)ms" : ""
            logEvent("结束录音: \(String(format: "%.2fs", recording.duration)), \(recording.byteCount) B\(tailSegment)")
        } catch {
            activeAudioCaptureGeneration = nil
            lastFailureUptime = uptimeProvider()
            airband.endRecordingSession()
            await mediaController.resumeIfPaused(afterDelayMilliseconds: resumeDelay)
            let stopDiag = audioService.lastStopDiagnosticsSummary
            let diagSegment = stopDiag.isEmpty ? "" : "（\(stopDiag)）"
            logEvent("停止录音失败: \(error.localizedDescription)\(diagSegment)")
            pcmForwardTask?.cancel()
            pcmForwardTask = nil
            await teardownRealtimeSession()
            resetLiveMeters()
            if settings.playSoundEffects { onSoundError?() }
            hudState = .error(message: error.localizedDescription, canRetry: false)
            finishTiming(outcome: PipelineTiming.outcomeFailed, failReason: Self.timingFailureReason(error))
            return
        }

        // Ensure any in-flight WS open handshake completes and drains pendingPCMChunks before flushing tail.
        if let connectTask = realtimeConnectTask {
            _ = await connectTask.value
            realtimeConnectTask = nil
        }
        if activeMode == .realtimeWS {
            timing.markHandshakeDone()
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
                timing.markLLMStarted()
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
                timing.markLLMFinished()
            }

            timing.markPasteStarted()
            let delivery = await pasteController.deliver(
                text: finalText,
                restoreClipboard: settings.restoreClipboardAfterPaste
            )
            timing.markPasteFinished()
            finishTiming(outcome: Self.timingOutcome(delivery), failReason: nil)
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
            finishTiming(outcome: PipelineTiming.outcomeFailed, failReason: Self.timingFailureReason(error))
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
                timing.markFinalizing(snapshot: await wsSession.timingSnapshot)
                let commitStartedAt = pipelineClock.now()
                do {
                    let wsText = try await wsSession.commitAndFinish()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    timing.setCommitWait(ms: PipelineTimingRecording.ms(from: commitStartedAt, to: pipelineClock.now()))
                    timing.updateEvents(from: await wsSession.timingSnapshot)
                    if !wsText.isEmpty {
                        logEvent("Realtime 完成（\(wsText.count) 字）")
                        return (wsText, "realtime", .realtimeWS, sttModel)
                    }
                } catch {
                    timing.setCommitWait(ms: PipelineTimingRecording.ms(from: commitStartedAt, to: pipelineClock.now()))
                    timing.updateEvents(from: await wsSession.timingSnapshot)
                    logEvent("Realtime 异常: \(error.localizedDescription)")
                    await wsSession.cancel()
                    if !settings.realtimeFallbackToHTTP {
                        throw error
                    }
                }
            }

            if settings.realtimeFallbackToHTTP {
                logEvent("Realtime 无结果，自动回退 HTTP STT（\(settings.sttModel)）")
                timing.markHTTPStarted()
                let fallback = try await gatewayClient.transcribe(
                    wavData: recording.wavData,
                    settings: settings,
                    apiKey: normalizedKey(gatewayAPIKey)
                )
                let cleaned = fallback.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { throw VoiceInputError.emptyTranscript }
                timing.markHTTPFinished(fallback: true)
                logEvent("HTTP 回退转写完成（provider=\(fallback.provider ?? "-"), \(fallback.latencyMs)ms）")
                return (cleaned, fallback.provider, .batchHTTP, settings.sttModel)
            }

            let detail = realtimeFailureReason ?? "Realtime 会话未返回转写文本"
            throw VoiceInputError.realtimeConnectionFailed(detail)
        }

        timing.markHTTPStarted()
        let result = try await gatewayClient.transcribe(
            wavData: recording.wavData,
            settings: settings,
            apiKey: normalizedKey(gatewayAPIKey)
        )
        let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw VoiceInputError.emptyTranscript }
        timing.markHTTPFinished(fallback: false)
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
        case .idle, .starting, .polishing, .success, .error:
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

    /// Writes the timing record for the dictation that just ended, when the switch is on.
    /// Records only dictations that reached a stop trigger; cancelled during start writes nothing.
    private func finishTiming(outcome: String, failReason: String?) {
        guard settings.pipelineTimingExport, timing.hasStop else { return }
        let record = timing.makeRecord(
            appVersion: currentAppVersion,
            mode: settings.transcriptionMode == .realtimeWS ? PipelineTiming.modeRealtime : PipelineTiming.modeHTTP,
            sttModel: sttModelForTiming,
            polish: settings.enableLLMRewrite,
            polishModel: settings.enableLLMRewrite ? settings.llmModel : nil,
            audioMs: timingAudio?.durationMs ?? 0,
            audioBytes: timingAudio?.byteCount ?? 0,
            outcome: outcome,
            failReason: failReason
        )
        if let record {
            timingSink.append(record)
        }
        timing.discard()
        timingAudio = nil
    }

    private static func timingOutcome(_ delivery: DeliveryOutcome) -> String {
        switch delivery {
        case .pasted: return PipelineTiming.outcomePasted
        case .copiedOnly: return PipelineTiming.outcomeCopied
        }
    }

    /// Stable, content-free failure labels so `failReason` groups cleanly and never leaks transcripts.
    private static func timingFailureReason(_ error: Error) -> String {
        if let error = error as? VoiceInputError {
            switch error {
            case .emptyTranscript: return "emptyTranscript"
            case .realtimeConnectionFailed: return "realtimeConnectionFailed"
            case .networkFailure: return "networkFailure"
            case .unauthorized: return "unauthorized"
            case .gatewayRateLimited: return "rateLimited"
            case .gatewayServerError: return "gatewayServerError"
            case .payloadTooLarge: return "payloadTooLarge"
            case .recordingTooShort: return "recordingTooShort"
            case .emptyAudioData: return "emptyAudioData"
            case .invalidResponse: return "invalidResponse"
            case .audioEngineFailure: return "audioEngineFailure"
            case .llmRewriteFailed: return "llmRewriteFailed"
            case .storageError: return "storageError"
            case .keychainError: return "keychainError"
            case .microphonePermissionDenied, .accessibilityPermissionMissing, .inputMonitoringPermissionMissing:
                return "permission"
            case .invalidGatewayURL: return "invalidGatewayURL"
            case .updateFailed: return "updateFailed"
            }
        }
        if error is CancellationError { return "cancelled" }
        return "other"
    }

    private var sttModelForTiming: String {
        settings.transcriptionMode == .realtimeWS
            ? RealtimeTranscriptionClient.resolvedTranscriptionModel(from: settings.realtimeModel)
            : settings.sttModel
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
                _ = self.dispatchHotkeyEvent(event)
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

    func recordDiagnosticEvent(_ message: String) {
        logEvent(message)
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
        case .starting(let locked): return locked ? "starting(locked)" : "starting(hold)"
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

private enum StartRaceOutcome: Sendable {
    case finished
    case failed(Error)
    case timedOut
    case cancelled
}

private final class StartContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<StartRaceOutcome, Never>?
    private var pendingOutcome: StartRaceOutcome?
    private var hasSettled = false

    func store(_ continuation: CheckedContinuation<StartRaceOutcome, Never>) {
        let early: StartRaceOutcome? = lock.withLock {
            if let outcome = pendingOutcome {
                pendingOutcome = nil
                return outcome
            }
            self.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(returning: early)
        }
    }

    @discardableResult
    func tryResolve(with outcome: StartRaceOutcome) -> Bool {
        let result: (accepted: Bool, cont: CheckedContinuation<StartRaceOutcome, Never>?) = lock.withLock {
            guard !hasSettled else {
                return (false, nil)
            }
            hasSettled = true
            if let existing = continuation {
                continuation = nil
                return (true, existing)
            }
            pendingOutcome = outcome
            return (true, nil)
        }
        if let cont = result.cont {
            cont.resume(returning: outcome)
        }
        return result.accepted
    }
}

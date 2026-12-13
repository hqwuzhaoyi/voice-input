import ActivityKit
import Foundation
import Observation
import OSLog
import UIKit

/// Central `@MainActor` state machine and pipeline coordinator for `VoiceInputiOS`.
/// Handles foreground/background audio capture, Realtime WS / HTTP transcription,
/// LLM polish, App Group IPC sync with `VoiceInputKeyboard`, and `ActivityKit` updates.
@MainActor
@Observable
final class IOSVoiceCoordinator {
    private static let logger = Logger(subsystem: "com.shawn.voiceinput.ios", category: "coordinator")

    enum UIState: Equatable, Sendable {
        case idle
        case starting
        case recording(liveTranscript: String)
        case transcribing
        case polishing
        case success(entry: TranscriptEntry)
        case error(message: String, canRetry: Bool)
    }

    enum AppTab: Hashable, Sendable {
        case dictation
        case history
        case settings
    }

    var selectedTab: AppTab = .dictation
    var state: UIState = .idle
    var audioLevels: [Float] = [Float](repeating: 0, count: 9)
    var recordingDuration: TimeInterval = 0
    var isRealtimeConnected: Bool = false
    var isBackgroundSessionActive: Bool = false
    var sessionActivatedFromKeyboard: Bool = false
    var isMicrophoneAuthorized: Bool = IOSAudioRecordingService.isMicrophoneAuthorized

    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            settingsStore.save(settings)
            publishIPCState()
        }
    }

    var gatewayAPIKey: String {
        didSet {
            guard gatewayAPIKey != oldValue else { return }
            persistSecret(gatewayAPIKey, kind: .gatewayAPIKey)
        }
    }

    var llmAPIKey: String {
        didSet {
            guard llmAPIKey != oldValue else { return }
            persistSecret(llmAPIKey, kind: .llmAPIKey)
        }
    }

    var gatewayHealth: GatewayHealthResult?
    var isTestingGateway: Bool = false
    var isTestingLLM: Bool = false
    var llmTestResult: String?
    private(set) var history: [TranscriptEntry] = []

    @ObservationIgnored private let audioService: any AudioRecordingServicing
    @ObservationIgnored private let backgroundAudioController: IOSAudioRecordingService?
    @ObservationIgnored private let gatewayClient: any VoiceGatewayClientProtocol
    @ObservationIgnored private let realtimeClient: any RealtimeTranscriptionClientProtocol
    @ObservationIgnored private let llmClient: any LLMRewriteClientProtocol
    @ObservationIgnored private let keychain: any KeychainStoring
    @ObservationIgnored private let settingsStore: any SettingsStoring
    @ObservationIgnored private let historyStore: any HistoryStoring
    @ObservationIgnored private let ipcDefaults: UserDefaults
    @ObservationIgnored private let enableSystemSideEffects: Bool

    @ObservationIgnored private var darwinObserver: DarwinNotificationObserver?
    @ObservationIgnored nonisolated(unsafe) private var terminateObserver: NSObjectProtocol?
    @ObservationIgnored private var levelStreamTask: Task<Void, Never>?
    @ObservationIgnored private var pcmForwardTask: Task<Void, Never>?
    @ObservationIgnored private var realtimeEventsTask: Task<Void, Never>?
    @ObservationIgnored private var realtimeConnectTask: Task<Bool, Never>?
    @ObservationIgnored private var activeRealtimeSession: (any RealtimeTranscriptionSessionProtocol)?
    @ObservationIgnored private var pendingPCMChunks: [Data] = []
    @ObservationIgnored private var realtimeLiveText: String = ""
    @ObservationIgnored private var lastRetryAudio: RecordingResult?
    @ObservationIgnored private var liveActivityID: String?
    @ObservationIgnored private var lastIPCLevelsUpdateAt: Date = .distantPast
    @ObservationIgnored private var lastActivityUpdateAt: Date = .distantPast
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var recordingAttemptID: UInt64 = 0

    static let shared = IOSVoiceCoordinator.makeLive()

    init(
        audioService: any AudioRecordingServicing,
        backgroundAudioController: IOSAudioRecordingService? = nil,
        gatewayClient: any VoiceGatewayClientProtocol,
        realtimeClient: any RealtimeTranscriptionClientProtocol,
        llmClient: any LLMRewriteClientProtocol,
        keychain: any KeychainStoring,
        settingsStore: any SettingsStoring,
        historyStore: any HistoryStoring,
        ipcDefaults: UserDefaults = SharedAppGroup.userDefaults,
        enableSystemSideEffects: Bool = true
    ) {
        self.audioService = audioService
        self.backgroundAudioController = backgroundAudioController
        self.gatewayClient = gatewayClient
        self.realtimeClient = realtimeClient
        self.llmClient = llmClient
        self.keychain = keychain
        self.settingsStore = settingsStore
        self.historyStore = historyStore
        self.ipcDefaults = ipcDefaults
        self.enableSystemSideEffects = enableSystemSideEffects

        self.settings = settingsStore.load()
        self.gatewayAPIKey = (try? keychain.read(key: .gatewayAPIKey)) ?? ""
        self.llmAPIKey = (try? keychain.read(key: .llmAPIKey)) ?? ""

        backgroundAudioController?.onBackgroundSessionInvalidated = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                Self.logger.warning("Background audio session invalidated externally")
                self.isBackgroundSessionActive = false
                self.sessionActivatedFromKeyboard = false
                self.publishIPCState()
                await self.syncLiveActivity()
            }
        }

        if enableSystemSideEffects {
            setupDarwinObservers()
            terminateObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isBackgroundSessionActive = false
                    self.publishIPCState()
                }
            }
        }
    }

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
    }

    static func makeLive() -> IOSVoiceCoordinator {
        let audioService = IOSAudioRecordingService()
        return IOSVoiceCoordinator(
            audioService: audioService,
            backgroundAudioController: audioService,
            gatewayClient: VoiceGatewayClient(),
            realtimeClient: RealtimeTranscriptionClient(),
            llmClient: LLMRewriteClient(),
            keychain: KeychainStore(service: SharedAppGroup.keychainService),
            settingsStore: SettingsStore(userDefaults: SharedAppGroup.userDefaults),
            historyStore: HistoryStore(fileURL: SharedAppGroup.historyFileURL),
            ipcDefaults: SharedAppGroup.userDefaults,
            enableSystemSideEffects: true
        )
    }

    func start(probeGateway: Bool = true) async {
        isMicrophoneAuthorized = IOSAudioRecordingService.isMicrophoneAuthorized
        reconcileBackgroundSessionState()
        guard !isStarted else { return }
        isStarted = true

        history = (try? await historyStore.loadEntries()) ?? []
        publishIPCState()

        if probeGateway {
            await testGatewayConnection()
        }
    }

    func refreshStatus() async {
        isMicrophoneAuthorized = IOSAudioRecordingService.isMicrophoneAuthorized
        reconcileBackgroundSessionState()
        history = (try? await historyStore.loadEntries()) ?? history
        settings = settingsStore.load()
        publishIPCState()
    }

    func handleHostPing() async {
        let wasActive = isBackgroundSessionActive
        if isBackgroundSessionActive,
           let backgroundAudioController,
           !backgroundAudioController.isBackgroundSessionRunning {
            await backgroundAudioController.endBackgroundSession()
            isBackgroundSessionActive = false
            sessionActivatedFromKeyboard = false
            await syncLiveActivity()
        }
        Self.logger.notice("handleHostPing wasActive=\(wasActive) nowActive=\(self.isBackgroundSessionActive)")
        publishIPCState()
    }

    /// Reloads shared `AppSettings` written by the keyboard extension so mode / AI polish toggles take effect immediately.
    func reloadSharedSettings() {
        let loaded = settingsStore.load()
        guard loaded != settings else { return }
        settings = loaded
        Self.logger.notice("Reloaded shared settings mode=\(loaded.transcriptionMode.rawValue) polish=\(loaded.enableLLMRewrite)")
        if enableSystemSideEffects {
            Task { [weak self] in
                await self?.syncLiveActivity()
            }
        }
    }

    private func reconcileBackgroundSessionState() {
        if isBackgroundSessionActive,
           let backgroundAudioController,
           !backgroundAudioController.isBackgroundSessionRunning {
            isBackgroundSessionActive = false
            sessionActivatedFromKeyboard = false
        }
    }

    func requestMicrophonePermission() async {
        isMicrophoneAuthorized = await IOSAudioRecordingService.requestMicrophonePermission()
    }

    // MARK: - Deep Links & Background Session

    func handleIncomingURL(_ url: URL) async {
        guard url.scheme?.lowercased() == "voiceinput" else { return }
        let target = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()

        switch target {
        case "record":
            selectedTab = .dictation
            if !isBackgroundSessionActive {
                await setBackgroundSessionEnabled(true)
            }
            if isRecording {
                await stopRecording()
            } else {
                await startRecording()
            }
        case "session":
            selectedTab = .dictation
            await setBackgroundSessionEnabled(true)
            if isBackgroundSessionActive {
                sessionActivatedFromKeyboard = true
                fireSuccessHaptic()
            }
        case "settings":
            selectedTab = .settings
        case "configure":
            if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
                if let gateway = items.first(where: { $0.name == "gateway" })?.value?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !gateway.isEmpty {
                    settings.gatewayBaseURL = gateway
                }
                if let rawMode = items.first(where: { $0.name == "mode" })?.value?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   let mode = TranscriptionMode(rawValue: rawMode) {
                    settings.transcriptionMode = mode
                }
                if let key = items.first(where: { $0.name == "key" })?.value?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                    gatewayAPIKey = key
                }
            }
            await testGatewayConnection()
        default:
            break
        }
    }

    func toggleBackgroundSession() async {
        await setBackgroundSessionEnabled(!isBackgroundSessionActive)
    }

    func setBackgroundSessionEnabled(_ enabled: Bool) async {
        Self.logger.notice("setBackgroundSessionEnabled enabled=\(enabled)")
        if enabled {
            do {
                try await backgroundAudioController?.prepareBackgroundSession()
                isMicrophoneAuthorized = true
                isBackgroundSessionActive = true
                publishIPCState()
                await syncLiveActivity()
            } catch {
                Self.logger.error("setBackgroundSessionEnabled(true) failed: \(error.localizedDescription)")
                isBackgroundSessionActive = false
                state = .error(message: error.localizedDescription, canRetry: false)
                publishIPCState(errorMessage: error.localizedDescription)
            }
        } else {
            await backgroundAudioController?.endBackgroundSession()
            isBackgroundSessionActive = false
            sessionActivatedFromKeyboard = false
            publishIPCState()
            await syncLiveActivity()
        }
    }

    // MARK: - Recording Lifecycle

    var isStarting: Bool {
        if case .starting = state { return true }
        return false
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    var isStartingOrRecording: Bool {
        isStarting || isRecording
    }

    func toggleRecording() async {
        if isStarting {
            await cancelRecording()
        } else if isRecording {
            await stopRecording()
        } else {
            await startRecording()
        }
    }

    func startRecording() async {
        switch state {
        case .idle, .success, .error:
            sessionActivatedFromKeyboard = false
        case .starting, .recording, .transcribing, .polishing:
            return
        }

        Self.logger.notice("startRecording requested bgActive=\(self.isBackgroundSessionActive)")
        recordingAttemptID &+= 1
        let attemptID = recordingAttemptID

        await teardownRealtimeSession()
        cancelActiveRecordingTasks()
        resetLiveMeters()

        state = .starting
        publishIPCState()

        do {
            try await audioService.startRecording(deviceUID: nil)
            isMicrophoneAuthorized = true
        } catch {
            guard recordingAttemptID == attemptID else { return }
            Self.logger.error("startRecording failed: \(error.localizedDescription)")
            fireErrorHaptic()
            state = .error(message: error.localizedDescription, canRetry: false)
            publishIPCState(errorMessage: error.localizedDescription)
            await syncLiveActivity()
            return
        }

        guard recordingAttemptID == attemptID, state == .starting else {
            await audioService.cancelRecording()
            return
        }

        Self.logger.notice("startRecording entered recording state attemptID=\(attemptID)")
        fireImpactHaptic(.medium)
        state = .recording(liveTranscript: "")
        publishIPCState()
        startLevelStreamMonitor()
        await syncLiveActivity()

        if settings.transcriptionMode == .realtimeWS {
            startRealtimeStreamingPipeline()
        }
    }

    func stopRecording() async {
        if case .starting = state {
            await cancelRecording()
            return
        }
        guard case .recording = state else { return }
        let activeMode = settings.transcriptionMode
        let sttModel = activeMode == .realtimeWS
            ? RealtimeTranscriptionClient.resolvedTranscriptionModel(from: settings.realtimeModel)
            : settings.sttModel

        fireImpactHaptic(.light)
        state = .transcribing
        publishIPCState()
        await syncLiveActivity()

        levelStreamTask?.cancel()
        levelStreamTask = nil

        let recording: RecordingResult
        do {
            recording = try await audioService.stopRecording()
        } catch {
            Self.logger.error("stopRecording failed: \(error.localizedDescription)")
            pcmForwardTask?.cancel()
            pcmForwardTask = nil
            await teardownRealtimeSession()
            resetLiveMeters()
            fireErrorHaptic()
            state = .error(message: error.localizedDescription, canRetry: false)
            publishIPCState(errorMessage: error.localizedDescription)
            await syncLiveActivity()
            return
        }

        if let connectTask = realtimeConnectTask {
            _ = await connectTask.value
            realtimeConnectTask = nil
        }

        if activeMode == .realtimeWS {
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

    func cancelRecording() async {
        Self.logger.notice("cancelRecording invoked")
        recordingAttemptID &+= 1
        cancelActiveRecordingTasks()
        await teardownRealtimeSession()
        await audioService.cancelRecording()
        resetLiveMeters()
        state = .idle
        publishIPCState()
        await syncLiveActivity()
    }

    func retryLastFailed() async {
        guard let cached = lastRetryAudio else { return }
        switch state {
        case .idle, .error, .success:
            break
        case .starting, .recording, .transcribing, .polishing:
            return
        }

        state = .transcribing
        publishIPCState()
        await syncLiveActivity()

        await transcribePolishAndDeliver(
            recording: cached,
            mode: .batchHTTP,
            sttModel: settings.sttModel,
            wsSession: nil
        )
    }

    // MARK: - Pipeline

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
                state = .polishing
                publishIPCState()
                await syncLiveActivity()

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
                    // Graceful degradation: preserve raw transcript if external LLM fails.
                }
            }

            let entry = TranscriptEntry(
                createdAt: Date(),
                rawText: rawText,
                polishedText: polishedText,
                finalText: finalText,
                duration: recording.duration,
                provider: provider,
                sttModel: effectiveModel,
                mode: effectiveMode,
                wasPolished: wasPolished,
                deliveryOutcome: .copiedOnly(reason: "剪贴板")
            )

            try? await historyStore.append(entry)
            history = (try? await historyStore.loadEntries()) ?? ([entry] + history)

            if enableSystemSideEffects {
                UIPasteboard.general.string = finalText
                fireSuccessHaptic()
            }

            state = .success(entry: entry)
            publishIPCState(pendingInsertText: finalText, pendingInsertID: entry.id)
            if enableSystemSideEffects {
                SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Event.transcriptReady)
            }
            await syncLiveActivity()
        } catch {
            fireErrorHaptic()
            state = .error(message: error.localizedDescription, canRetry: lastRetryAudio != nil)
            publishIPCState(errorMessage: error.localizedDescription)
            await syncLiveActivity()
        }
    }

    private func resolveTranscript(
        recording: RecordingResult,
        mode: TranscriptionMode,
        sttModel: String,
        wsSession: (any RealtimeTranscriptionSessionProtocol)?
    ) async throws -> (text: String, provider: String?, mode: TranscriptionMode, model: String) {
        if mode == .realtimeWS, let wsSession {
            do {
                let committedText = try await wsSession.commitAndFinish()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackAccumulated = realtimeLiveText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = committedText.isEmpty ? fallbackAccumulated : committedText

                await cleanupRealtimeEventStream()
                isRealtimeConnected = false

                if !resolved.isEmpty {
                    let effectiveRealtimeModel = RealtimeTranscriptionClient.resolvedTranscriptionModel(from: settings.realtimeModel)
                    return (resolved, "realtime", .realtimeWS, effectiveRealtimeModel)
                }
                if !settings.realtimeFallbackToHTTP {
                    throw VoiceInputError.emptyTranscript
                }
            } catch {
                await cleanupRealtimeEventStream()
                await wsSession.cancel()
                isRealtimeConnected = false
                if !settings.realtimeFallbackToHTTP {
                    throw error
                }
            }
        } else if mode == .realtimeWS, !settings.realtimeFallbackToHTTP {
            throw VoiceInputError.realtimeConnectionFailed("Realtime 会话尚未就绪。")
        }

        let sttResult = try await gatewayClient.transcribe(
            wavData: recording.wavData,
            settings: settings,
            apiKey: normalizedKey(gatewayAPIKey)
        )
        let cleaned = sttResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw VoiceInputError.emptyTranscript
        }
        return (cleaned, sttResult.provider, .batchHTTP, sttModel)
    }

    // MARK: - Realtime & Level Streams

    private func startLevelStreamMonitor() {
        levelStreamTask?.cancel()
        levelStreamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await frame in audioService.audioLevelStream {
                if Task.isCancelled { break }
                self.audioLevels = frame.bands
                self.recordingDuration = frame.duration
                let now = Date()
                if now.timeIntervalSince(self.lastIPCLevelsUpdateAt) >= 0.06 {
                    self.lastIPCLevelsUpdateAt = now
                    self.publishIPCState()
                }
                await self.throttleActivityUpdate()
            }
        }
    }

    private func startRealtimeStreamingPipeline() {
        realtimeLiveText = ""
        pendingPCMChunks.removeAll()
        isRealtimeConnected = false

        pcmForwardTask?.cancel()
        pcmForwardTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await chunk in audioService.pcmChunkStream {
                if Task.isCancelled { break }
                if let session = self.activeRealtimeSession {
                    try? await session.sendAudioChunk(chunk.pcm16Data)
                } else {
                    self.pendingPCMChunks.append(chunk.pcm16Data)
                    if self.pendingPCMChunks.count > 120 {
                        self.pendingPCMChunks.removeFirst(self.pendingPCMChunks.count - 120)
                    }
                }
            }
        }

        let snapshotSettings = settings
        let snapshotKey = normalizedKey(gatewayAPIKey)
        realtimeConnectTask?.cancel()
        realtimeConnectTask = Task { @MainActor [weak self] in
            guard let self else { return false }
            do {
                let session = try await realtimeClient.openSession(settings: snapshotSettings, apiKey: snapshotKey)
                if Task.isCancelled {
                    await session.cancel()
                    return false
                }

                self.activeRealtimeSession = session
                let buffered = self.pendingPCMChunks
                self.pendingPCMChunks.removeAll()
                for data in buffered {
                    try? await session.sendAudioChunk(data)
                }

                self.realtimeEventsTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    for await event in session.events {
                        if Task.isCancelled { break }
                        self.handleRealtimeEvent(event)
                    }
                }
                return true
            } catch {
                self.isRealtimeConnected = false
                return false
            }
        }
    }

    private func handleRealtimeEvent(_ event: RealtimeTranscriptEvent) {
        switch event {
        case .connected:
            isRealtimeConnected = true
        case .delta(let delta):
            realtimeLiveText += delta
            if case .recording = state {
                state = .recording(liveTranscript: realtimeLiveText)
                publishIPCState()
                Task { await syncLiveActivity() }
            }
        case .partialReplace(let replacement):
            realtimeLiveText = replacement
            if case .recording = state {
                state = .recording(liveTranscript: realtimeLiveText)
                publishIPCState()
                Task { await syncLiveActivity() }
            }
        case .completed(let finalText):
            let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                realtimeLiveText = trimmed
            }
            if case .recording = state {
                state = .recording(liveTranscript: realtimeLiveText)
                publishIPCState()
                Task { await syncLiveActivity() }
            }
        case .error:
            isRealtimeConnected = false
        }
    }

    private func cancelActiveRecordingTasks() {
        levelStreamTask?.cancel()
        levelStreamTask = nil
        pcmForwardTask?.cancel()
        pcmForwardTask = nil
        realtimeConnectTask?.cancel()
        realtimeConnectTask = nil
    }

    private func cleanupRealtimeEventStream() async {
        realtimeEventsTask?.cancel()
        realtimeEventsTask = nil
    }

    private func teardownRealtimeSession() async {
        await cleanupRealtimeEventStream()
        if let session = activeRealtimeSession {
            activeRealtimeSession = nil
            await session.cancel()
        }
        pendingPCMChunks.removeAll()
        realtimeLiveText = ""
        isRealtimeConnected = false
    }

    private func resetLiveMeters() {
        audioLevels = [Float](repeating: 0, count: 9)
        recordingDuration = 0
        isRealtimeConnected = false
    }

    // MARK: - History & Network Actions

    func deleteHistoryEntry(id: UUID) async {
        try? await historyStore.delete(id: id)
        history = (try? await historyStore.loadEntries()) ?? history.filter { $0.id != id }
    }

    func clearHistory() async {
        try? await historyStore.clearAll()
        history = []
    }

    func testGatewayConnection() async {
        guard !isTestingGateway else { return }
        isTestingGateway = true
        let result = await gatewayClient.testConnection(
            baseURL: settings.gatewayBaseURL,
            apiKey: normalizedKey(gatewayAPIKey)
        )
        gatewayHealth = result
        isTestingGateway = false
    }

    func testLLMConnection() async {
        guard !isTestingLLM else { return }
        isTestingLLM = true
        llmTestResult = nil
        do {
            let output = try await llmClient.testConnection(
                settings: settings,
                apiKey: normalizedKey(llmAPIKey)
            )
            llmTestResult = output
        } catch {
            llmTestResult = "测试失败：\(error.localizedDescription)"
        }
        isTestingLLM = false
    }

    // MARK: - Cross-Process IPC & Live Activity

    private func setupDarwinObservers() {
        darwinObserver = DarwinNotificationObserver(registrations: [
            (SharedDictationIPC.Command.startRecord, { @MainActor @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    self?.reloadSharedSettings()
                    await self?.startRecording()
                }
            }),
            (SharedDictationIPC.Command.toggleRecord, { @MainActor @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    self?.reloadSharedSettings()
                    await self?.toggleRecording()
                }
            }),
            (SharedDictationIPC.Command.stopRecord, { @MainActor @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    await self?.stopRecording()
                }
            }),
            (SharedDictationIPC.Command.cancelRecord, { @MainActor @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    await self?.cancelRecording()
                }
            }),
            (SharedDictationIPC.Command.endSession, { @MainActor @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    await self?.setBackgroundSessionEnabled(false)
                }
            }),
            (SharedDictationIPC.Command.ping, { @MainActor @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    await self?.handleHostPing()
                }
            }),
            (SharedDictationIPC.Command.settingsChanged, { @MainActor @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    self?.reloadSharedSettings()
                }
            })
        ])
    }

    private func publishIPCState(
        pendingInsertText: String? = nil,
        pendingInsertID: UUID? = nil,
        errorMessage: String? = nil
    ) {
        let phase: DictationIPCPhase
        let liveText: String
        switch state {
        case .idle:
            phase = .idle
            liveText = ""
        case .starting:
            phase = .starting
            liveText = ""
        case .recording(let transcript):
            phase = .recording
            liveText = transcript
        case .transcribing, .polishing:
            phase = .processing
            liveText = ""
        case .success:
            phase = .ready
            liveText = ""
        case .error:
            phase = .error
            liveText = ""
        }

        let peak = audioLevels.max() ?? 0
        let isPolishingPhase: Bool
        if case .polishing = state {
            isPolishingPhase = true
        } else {
            isPolishingPhase = false
        }

        var existing = SharedDictationIPC.loadSnapshot(from: ipcDefaults)
        existing.phase = phase
        existing.sessionActive = isBackgroundSessionActive
        existing.liveTranscript = liveText
        existing.lastError = errorMessage
        existing.audioLevel = peak
        existing.audioLevels = audioLevels
        existing.duration = recordingDuration
        existing.isRealtimeConnected = isRealtimeConnected
        existing.isPolishing = isPolishingPhase
        existing.updatedAt = Date()
        if let pendingInsertText {
            existing.pendingInsertText = pendingInsertText
            existing.pendingInsertID = pendingInsertID
        }

        SharedDictationIPC.saveSnapshot(existing, to: ipcDefaults)
        if enableSystemSideEffects {
            SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Event.stateChanged)
        }
    }

    private func throttleActivityUpdate() async {
        let now = Date()
        if now.timeIntervalSince(lastActivityUpdateAt) >= 0.45 {
            lastActivityUpdateAt = now
            await syncLiveActivity()
        }
    }

    private func syncLiveActivity() async {
        guard enableSystemSideEffects else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let desiredState: VoiceInputActivityAttributes.ContentState?
        let modeLabel = settings.transcriptionMode == .realtimeWS ? "Realtime" : "HTTP"
        let peak = audioLevels.max() ?? 0

        switch state {
        case .recording(let liveTranscript):
            desiredState = VoiceInputActivityAttributes.ContentState(
                phase: .recording,
                modeLabel: modeLabel,
                liveTranscript: liveTranscript,
                elapsedSeconds: Int(recordingDuration.rounded(.down)),
                audioLevel: peak
            )
        case .transcribing, .polishing:
            desiredState = VoiceInputActivityAttributes.ContentState(
                phase: .processing,
                modeLabel: modeLabel,
                liveTranscript: "",
                elapsedSeconds: Int(recordingDuration.rounded(.down)),
                audioLevel: 0
            )
        case .error(let message, _):
            desiredState = VoiceInputActivityAttributes.ContentState(
                phase: .error,
                modeLabel: modeLabel,
                liveTranscript: message,
                elapsedSeconds: 0,
                audioLevel: 0
            )
        case .idle, .starting, .success:
            if isBackgroundSessionActive {
                desiredState = VoiceInputActivityAttributes.ContentState(
                    phase: .standby,
                    modeLabel: modeLabel,
                    liveTranscript: "",
                    elapsedSeconds: 0,
                    audioLevel: 0
                )
            } else {
                desiredState = nil
            }
        }

        if let desiredState {
            if let existingID = liveActivityID {
                let exists = await Self.updateActivity(id: existingID, state: desiredState)
                if !exists {
                    liveActivityID = Self.requestActivity(state: desiredState)
                }
            } else {
                liveActivityID = Self.requestActivity(state: desiredState)
            }
        } else if let existingID = liveActivityID {
            liveActivityID = nil
            await Self.endActivity(id: existingID)
        }
    }

    private nonisolated static func requestActivity(state: VoiceInputActivityAttributes.ContentState) -> String? {
        let content = ActivityContent(state: state, staleDate: nil)
        return try? Activity.request(
            attributes: VoiceInputActivityAttributes(sessionID: UUID().uuidString),
            content: content,
            pushType: nil
        ).id
    }

    private nonisolated static func updateActivity(id: String, state: VoiceInputActivityAttributes.ContentState) async -> Bool {
        guard let activity = Activity<VoiceInputActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return false
        }
        let content = ActivityContent(state: state, staleDate: nil)
        await activity.update(content)
        return true
    }

    private nonisolated static func endActivity(id: String) async {
        guard let activity = Activity<VoiceInputActivityAttributes>.activities.first(where: { $0.id == id }) else {
            return
        }
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    // MARK: - Helpers

    private func persistSecret(_ value: String, kind: SecretKeyKind) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try? keychain.delete(key: kind)
        } else {
            try? keychain.save(trimmed, for: kind)
        }
    }

    private func normalizedKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func fireImpactHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard enableSystemSideEffects else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    private func fireSuccessHaptic() {
        guard enableSystemSideEffects else { return }
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
    }

    private func fireErrorHaptic() {
        guard enableSystemSideEffects else { return }
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.error)
    }
}

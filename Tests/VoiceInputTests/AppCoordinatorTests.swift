import Foundation
import os
import XCTest
@testable import VoiceInput

@MainActor
final class AppCoordinatorTests: XCTestCase {
    // MARK: - 1. Standard HTTP Hold-to-Talk Flow

    func testStandardHTTPHoldToTalkFlow() async throws {
        let deps = MockDependencies()
        deps.gateway.nextResult = .success(
            STTResult(text: "你好，这是标准模式测试。", provider: "gemini:primary", latencyMs: 120)
        )
        deps.paste.nextOutcome = .pasted

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.handleHotkeyEvent(.holdStarted)
        if case .recording(let locked, _, _) = coordinator.hudState {
            XCTAssertFalse(locked)
        } else {
            XCTFail("Expected .recording state, got \(coordinator.hudState)")
        }

        deps.audio.emitLevel(AudioLevelFrame(rms: 0.5, bands: Array(repeating: 0.4, count: 9), duration: 1.8))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(coordinator.audioLevels.count, 9)
        XCTAssertEqual(coordinator.recordingDuration, 1.8, accuracy: 0.01)

        await coordinator.handleHotkeyEvent(.holdEnded)

        XCTAssertEqual(
            coordinator.hudState,
            .success(result: .pasted, preview: "你好，这是标准模式测试。")
        )
        XCTAssertEqual(deps.paste.deliveredTexts, ["你好，这是标准模式测试。"])
        XCTAssertEqual(deps.gateway.transcribeCalls, 1)
        XCTAssertEqual(coordinator.history.count, 1)
        XCTAssertEqual(coordinator.history.first?.finalText, "你好，这是标准模式测试。")
        XCTAssertEqual(coordinator.history.first?.provider, "gemini:primary")
        XCTAssertEqual(coordinator.history.first?.mode, .batchHTTP)
        XCTAssertNotNil(coordinator.lastRetryAudio)
        XCTAssertTrue(coordinator.diagnosticLogs.contains { $0.contains("开始录音") })
        XCTAssertTrue(coordinator.diagnosticLogs.contains { $0.contains("HTTP 转写完成") })
        XCTAssertTrue(coordinator.diagnosticLogs.contains { $0.contains("文本输出") })
    }

    // MARK: - 2. Realtime WS Flow with Live Deltas & LLM Polish

    func testRealtimeWSFlowWithLiveDeltasAndLLMPolish() async throws {
        let deps = MockDependencies()
        var settings = AppSettings.default
        settings.transcriptionMode = .realtimeWS
        settings.realtimeModel = "gpt-4o-transcribe"
        settings.enableLLMRewrite = true
        deps.settingsStore.stored = settings

        let session = MockRealtimeSession()
        session.finishText = "嗯那个今天测试一下实时语音输入"
        deps.realtime.nextSession = session
        deps.llm.nextRewriteResult = .success("今天测试一下实时语音输入。")
        deps.paste.nextOutcome = .pasted

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.handleHotkeyEvent(.handsFreeToggled)
        if case .recording(let locked, _, _) = coordinator.hudState {
            XCTAssertTrue(locked)
        } else {
            XCTFail("Expected locked .recording state")
        }

        // Wait for openSession to attach
        try await Task.sleep(for: .milliseconds(30))

        // Forward PCM chunk and verify WS receives it
        deps.audio.emitPCM(AudioPCMChunk(pcm16Data: Data(repeating: 0x11, count: 4800)))
        session.emit(.connected)
        session.emit(.delta("今天测试"))
        session.emit(.partialReplace("今天测试一下实时"))

        try await Task.sleep(for: .milliseconds(40))

        XCTAssertTrue(coordinator.isRealtimeConnected)
        XCTAssertFalse(session.receivedChunks.isEmpty)
        if case .recording(let locked, _, let live) = coordinator.hudState {
            XCTAssertTrue(locked)
            XCTAssertEqual(live, "今天测试一下实时")
        } else {
            XCTFail("Expected .recording with liveTranscript, got \(coordinator.hudState)")
        }

        // Toggle again to stop locked recording
        await coordinator.handleHotkeyEvent(.handsFreeToggled)

        XCTAssertEqual(
            coordinator.hudState,
            .success(result: .pasted, preview: "今天测试一下实时语音输入。")
        )
        XCTAssertEqual(deps.gateway.transcribeCalls, 0)
        XCTAssertEqual(deps.llm.rewriteCalls, 1)
        XCTAssertEqual(deps.paste.deliveredTexts, ["今天测试一下实时语音输入。"])
        XCTAssertEqual(coordinator.history.first?.rawText, "嗯那个今天测试一下实时语音输入")
        XCTAssertEqual(coordinator.history.first?.polishedText, "今天测试一下实时语音输入。")
        XCTAssertEqual(coordinator.history.first?.wasPolished, true)
        XCTAssertEqual(coordinator.history.first?.mode, .realtimeWS)
    }

    // MARK: - 3. Realtime WS Failure Auto-Fallback to HTTP WAV

    func testRealtimeWSFailureFallsBackToHTTPWhenEnabled() async throws {
        let deps = MockDependencies()
        var settings = AppSettings.default
        settings.transcriptionMode = .realtimeWS
        settings.realtimeFallbackToHTTP = true
        deps.settingsStore.stored = settings

        deps.realtime.openError = VoiceInputError.realtimeConnectionFailed("handshake 502")
        deps.gateway.nextResult = .success(
            STTResult(text: "HTTP 兜底转写成功。", provider: "openai:backup", latencyMs: 210)
        )

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.handleHotkeyEvent(.holdStarted)
        try await Task.sleep(for: .milliseconds(25))
        await coordinator.handleHotkeyEvent(.holdEnded)

        XCTAssertEqual(deps.gateway.transcribeCalls, 1)
        XCTAssertEqual(
            coordinator.hudState,
            .success(result: .pasted, preview: "HTTP 兜底转写成功。")
        )
        XCTAssertEqual(coordinator.history.first?.finalText, "HTTP 兜底转写成功。")
        XCTAssertEqual(coordinator.history.first?.mode, .batchHTTP)
    }

    // MARK: - 4. LLM Rewrite Failure Graceful Fallback

    func testLLMRewriteFailureGracefullyFallsBackToRawTranscript() async throws {
        let deps = MockDependencies()
        var settings = AppSettings.default
        settings.enableLLMRewrite = true
        deps.settingsStore.stored = settings

        deps.gateway.nextResult = .success(
            STTResult(text: "原始语音识别文本", provider: "gemini:primary", latencyMs: 95)
        )
        deps.llm.nextRewriteResult = .failure(VoiceInputError.llmRewriteFailed("HTTP 500"))

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.startManualRecording()
        await coordinator.stopManualRecording()

        XCTAssertEqual(deps.llm.rewriteCalls, 1)
        XCTAssertEqual(deps.paste.deliveredTexts, ["原始语音识别文本"])
        XCTAssertEqual(
            coordinator.hudState,
            .success(result: .pasted, preview: "原始语音识别文本")
        )
        XCTAssertEqual(coordinator.history.first?.wasPolished, false)
        XCTAssertEqual(coordinator.history.first?.finalText, "原始语音识别文本")
    }

    // MARK: - 5. Esc Cancel Discards Audio and Returns HUD to Idle

    func testEscCancelDiscardsAudioAndReturnsHUDToIdle() async throws {
        let deps = MockDependencies()
        var settings = AppSettings.default
        settings.transcriptionMode = .realtimeWS
        deps.settingsStore.stored = settings

        let session = MockRealtimeSession()
        deps.realtime.nextSession = session

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.handleHotkeyEvent(.holdStarted)
        try await Task.sleep(for: .milliseconds(25))

        await coordinator.handleHotkeyEvent(.cancelPressed)

        XCTAssertEqual(coordinator.hudState, .idle)
        XCTAssertTrue(deps.audio.didCancel)
        XCTAssertTrue(session.didCancel)
        XCTAssertEqual(deps.gateway.transcribeCalls, 0)
        XCTAssertTrue(deps.paste.deliveredTexts.isEmpty)
        XCTAssertTrue(coordinator.history.isEmpty)
    }

    // MARK: - 6. Retry After Transient STT Error Reuses Cached Audio

    func testRetryAfterTransientSTTErrorReusesCachedAudio() async throws {
        let deps = MockDependencies()
        deps.gateway.nextResult = .failure(VoiceInputError.networkFailure("timeout"))

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.handleHotkeyEvent(.holdStarted)
        await coordinator.handleHotkeyEvent(.holdEnded)

        if case .error(let message, let canRetry) = coordinator.hudState {
            XCTAssertTrue(canRetry)
            XCTAssertTrue(message.contains("timeout"))
        } else {
            XCTFail("Expected .error with canRetry=true, got \(coordinator.hudState)")
        }

        let cachedBytes = coordinator.lastRetryAudio?.wavData
        XCTAssertNotNil(cachedBytes)

        // Now gateway recovers and retry reuses the cached WAV
        deps.gateway.nextResult = .success(
            STTResult(text: "重试成功文本", provider: "gemini:primary", latencyMs: 110)
        )
        await coordinator.retryLastFailed()

        XCTAssertEqual(deps.gateway.transcribeCalls, 2)
        XCTAssertEqual(deps.gateway.lastWAVData, cachedBytes)
        XCTAssertEqual(
            coordinator.hudState,
            .success(result: .pasted, preview: "重试成功文本")
        )
        XCTAssertEqual(coordinator.history.count, 1)
        XCTAssertEqual(coordinator.history.first?.finalText, "重试成功文本")
    }

    // MARK: - 7. In-App Update Checks & Install State Machine

    func testUpdateCheckAndInstallLifecycle() async throws {
        let deps = MockDependencies()
        let release = AppUpdateRelease(
            tagName: "macos-v0.1.2",
            version: AppSemanticVersion(major: 0, minor: 1, patch: 2),
            title: "VoiceInput macOS v0.1.2",
            releaseNotes: "支持应用内自动更新",
            htmlURL: URL(string: "https://github.com/hqwuzhaoyi/voice-gateway/releases/tag/macos-v0.1.2")!,
            publishedAt: Date(),
            assetName: "VoiceInput-0.1.2-arm64.dmg",
            downloadURL: URL(string: "https://example.com/VoiceInput-0.1.2-arm64.dmg")!,
            assetSizeBytes: 1_350_000,
            expectedSHA256: nil
        )

        // Silent auto-check failure keeps .idle
        deps.updater.nextCheckResult = .failure(VoiceInputError.updateFailed("offline"))
        let coordinator = deps.makeCoordinator()
        await coordinator.checkForUpdates(userInitiated: false)
        XCTAssertEqual(coordinator.updateState, .idle)

        // User-initiated check failure transitions to .failed
        await coordinator.checkForUpdates(userInitiated: true)
        if case .failed(let message, _) = coordinator.updateState {
            XCTAssertTrue(message.contains("offline"))
        } else {
            XCTFail("Expected .failed state")
        }

        // Up-to-date when nil returned
        deps.updater.nextCheckResult = .success(nil)
        await coordinator.checkForUpdates(userInitiated: true)
        if case .upToDate = coordinator.updateState {
            // ok
        } else {
            XCTFail("Expected .upToDate state, got \(coordinator.updateState)")
        }

        // Available update -> install triggers progress, stage, and terminate callback
        deps.updater.nextCheckResult = .success(release)
        await coordinator.checkForUpdates(userInitiated: true)
        XCTAssertEqual(coordinator.updateState, .available(release))

        coordinator.installAvailableUpdate()
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(deps.updater.installCalls, 1)
        XCTAssertEqual(deps.terminateCalls, 1)
    }

    // MARK: - 8. Airband Settings Sync & Clean Termination

    func testAirbandSettingsSyncAndAutoEnablePersistence() async throws {
        let deps = MockDependencies()
        var settings = AppSettings.default
        settings.airbandEnabled = false
        settings.airbandPrewarmMic = true
        deps.settingsStore.stored = settings

        let coordinator = deps.makeCoordinator()
        XCTAssertFalse(coordinator.airband.isEnabled)
        XCTAssertTrue(coordinator.airband.prewarmMic)

        coordinator.settings.airbandPrewarmMic = false
        coordinator.settings.airbandIdleTimeout = .thirtyMinutes
        XCTAssertFalse(coordinator.airband.prewarmMic)
        XCTAssertEqual(coordinator.airband.idleTimeout, .thirtyMinutes)
        XCTAssertEqual(deps.settingsStore.stored.airbandIdleTimeout, .thirtyMinutes)

        coordinator.airband.isEnabled = true
        coordinator.airband.onAutoEnabled?()
        XCTAssertTrue(coordinator.settings.airbandEnabled)
        XCTAssertTrue(deps.settingsStore.stored.airbandEnabled)

        coordinator.shutdownForTermination()
    }

    func testRecordingSessionPreservesAirbandKeeperAndHighStereo() async throws {
        let hardware = ScriptedHeadsetHardware()
        let keeper = RecordingInputKeeper(hardware: hardware)
        var volume = StereoHFPTransitionConfig.default
        volume.fadeOutDuration = 0.01
        volume.fadeOutSteps = 2
        volume.fadeOutMaxDuration = 0.02
        volume.postFadeOutSettle = 0
        volume.entryFadeInDuration = 0.01
        volume.entryFadeInSteps = 2
        volume.entrySettleDelay = 0.05
        volume.volumeSyncInterval = 0.01
        volume.volumeSyncTimeout = 0.1
        volume.rebalanceCheckDelays = []

        var timing = HighStereoTimingConfig.default
        timing.audioPauseRecheckDelay = 0.03
        timing.postEngageRefreshDelays = []

        let deps = MockDependencies()
        var settings = AppSettings.default
        settings.airbandEnabled = true
        settings.airbandPrewarmMic = true
        settings.airbandAutoEnableOnConnect = true
        deps.settingsStore.stored = settings

        let airband = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            timing: timing,
            volumeConfig: volume,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            startMonitoring: true,
            hidLister: FakeHIDLister(),
            initialSettings: settings
        )
        let coordinator = deps.makeCoordinator(airband: airband)
        await coordinator.start()

        let deadline = Date().addingTimeInterval(3)
        while !(airband.state == .activeHighStereo && keeper.isHolding) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(keeper.isHolding)
        let eventsBeforeRecording = hardware.recordedEvents

        let keeperAliveFlag = OSAllocatedUnfairLock(initialState: false)
        deps.audio.onStartRecording = {
            let alive = keeper.isHolding
            keeperAliveFlag.withLock { $0 = alive }
        }

        await coordinator.handleHotkeyEvent(.holdStarted)
        XCTAssertTrue(
            keeperAliveFlag.withLock { $0 },
            "Standby InputKeeper must remain alive so recording can attach without CoreAudio teardown"
        )
        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(hardware.btfoWrites, [1])

        await coordinator.handleHotkeyEvent(.holdEnded)
        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(hardware.recordedEvents, eventsBeforeRecording)

        // Also verifies cancelRecording leaves InputKeeper intact.
        await coordinator.handleHotkeyEvent(.handsFreeToggled)
        XCTAssertTrue(keeper.isHolding)
        await coordinator.handleHotkeyEvent(.cancelPressed)
        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(hardware.recordedEvents, eventsBeforeRecording)

        coordinator.shutdownForTermination()
    }

    func testFinishRecordingWaitsForRecommendedTailDelayAndLogsIt() async throws {
        let deps = MockDependencies()
        deps.audio.recommendedStopTailDelay = 0.08
        deps.gateway.nextResult = .success(
            STTResult(text: "尾采测试通过。", provider: "openai:Pro", latencyMs: 80)
        )
        deps.paste.nextOutcome = .pasted

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.handleHotkeyEvent(.holdStarted)
        let releaseAt = Date()
        await coordinator.handleHotkeyEvent(.holdEnded)

        let stopCalledAt = try XCTUnwrap(deps.audio.stopCalledAt)
        let elapsed = stopCalledAt.timeIntervalSince(releaseAt)
        XCTAssertGreaterThanOrEqual(elapsed, 0.06)
        XCTAssertEqual(
            coordinator.hudState,
            .success(result: .pasted, preview: "尾采测试通过。")
        )
        XCTAssertEqual(deps.paste.deliveredTexts, ["尾采测试通过。"])
        XCTAssertTrue(coordinator.diagnosticLogs.contains { $0.contains("尾采=80ms") })
    }

    func testAutoPauseMediaDuringDictationRespectsSettingAndCancels() async {
        let deps = MockDependencies()
        deps.settingsStore.stored.autoPauseMediaWhileRecording = true
        deps.settingsStore.stored.playSoundEffects = true
        deps.media.pauseReturnValue = true
        deps.gateway.nextResult = .success(
            STTResult(text: "媒体自动暂停恢复", provider: "openai", latencyMs: 50)
        )
        deps.paste.nextOutcome = .pasted

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.handleHotkeyEvent(.holdStarted)
        XCTAssertEqual(deps.media.pauseCalls, 1)

        await coordinator.handleHotkeyEvent(.holdEnded)
        XCTAssertEqual(deps.media.resumeDelays, [200])

        // Also test cancel flow resumes with short delay
        deps.settingsStore.stored.playSoundEffects = false
        let coordinator2 = deps.makeCoordinator()
        await coordinator2.start()
        await coordinator2.handleHotkeyEvent(.handsFreeToggled)
        await coordinator2.handleHotkeyEvent(.cancelPressed)
        XCTAssertEqual(deps.media.pauseCalls, 2)
        XCTAssertEqual(deps.media.resumeDelays, [200, 50])

        // Disabled toggle must skip pauseIfPlaying and call cancelPendingResume
        deps.settingsStore.stored.autoPauseMediaWhileRecording = false
        let coordinator3 = deps.makeCoordinator()
        await coordinator3.start()
        await coordinator3.handleHotkeyEvent(.holdStarted)
        XCTAssertEqual(deps.media.pauseCalls, 2)
        XCTAssertEqual(deps.media.cancelCalls, 1)
    }

    func testBeginRecordingWaitsForMediaPauseToCompleteBeforeStartingAudioCapture() async throws {
        let deps = MockDependencies()
        deps.settingsStore.stored.autoPauseMediaWhileRecording = true
        deps.audio.prefersMediaPauseBeforeStartResult = true
        deps.media.pauseReturnValue = true
        deps.media.pauseDelayMilliseconds = 60

        let audioStartTime = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
        deps.audio.onStartRecording = {
            audioStartTime.withLock { $0 = ProcessInfo.processInfo.systemUptime }
        }

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        await coordinator.handleHotkeyEvent(.holdStarted)

        let pauseDone = try XCTUnwrap(deps.media.pauseFinishedAt)
        let captureStart = try XCTUnwrap(audioStartTime.withLock { $0 })
        XCTAssertEqual(deps.media.pauseWaitForSilenceFlags, [true])
        XCTAssertGreaterThanOrEqual(captureStart, pauseDone)
        XCTAssertTrue(coordinator.diagnosticLogs.contains { $0.contains("已自动暂停媒体播放（等待") })
    }

    func testBeginRecordingStartsImmediatelyWithNonBlockingFadeForLocalOrPrewarmedMic() async throws {
        let deps = MockDependencies()
        deps.settingsStore.stored.autoPauseMediaWhileRecording = true
        deps.audio.prefersMediaPauseBeforeStartResult = false
        deps.media.pauseReturnValue = true
        deps.media.pauseDelayMilliseconds = 80

        let audioStartTime = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
        deps.audio.onStartRecording = {
            audioStartTime.withLock { $0 = ProcessInfo.processInfo.systemUptime }
        }

        let coordinator = deps.makeCoordinator()
        await coordinator.start()

        let startedAt = ProcessInfo.processInfo.systemUptime
        await coordinator.handleHotkeyEvent(.holdStarted)

        let captureStart = try XCTUnwrap(audioStartTime.withLock { $0 })
        let startDelay = captureStart - startedAt
        XCTAssertEqual(deps.media.pauseWaitForSilenceFlags, [false])
        XCTAssertLessThan(startDelay, 0.04)
        XCTAssertTrue(coordinator.diagnosticLogs.contains { $0.contains("已触发媒体淡出暂停（") })
    }
}

// MARK: - Swift 6 Protocol Mocks

@MainActor
private final class MockDependencies {
    let audio = MockAudioRecordingService()
    let hotkey = MockHotkeyMonitorService()
    let paste = MockPasteController()
    let gateway = MockVoiceGatewayClient()
    let realtime = MockRealtimeTranscriptionClient()
    let llm = MockLLMRewriteClient()
    let keychain = InMemoryKeychainStore()
    let settingsStore = InMemorySettingsStore()
    let historyStore = InMemoryHistoryStore()
    let updater = MockAppUpdateService()
    let media = MockMediaPlaybackController()
    var terminateCalls = 0

    func makeCoordinator(airband: AirbandController = .makeInactive()) -> AppCoordinator {
        AppCoordinator(
            audioService: audio,
            hotkeyService: hotkey,
            pasteController: paste,
            gatewayClient: gateway,
            realtimeClient: realtime,
            llmClient: llm,
            keychain: keychain,
            settingsStore: settingsStore,
            historyStore: historyStore,
            airband: airband,
            mediaController: media,
            updateService: updater,
            onTerminateForUpdate: { [weak self] in
                self?.terminateCalls += 1
            }
        )
    }
}

private final class MockAudioRecordingService: AudioRecordingServicing, @unchecked Sendable {
    private let levelContinuation: AsyncStream<AudioLevelFrame>.Continuation
    private let pcmContinuation: AsyncStream<AudioPCMChunk>.Continuation

    let audioLevelStream: AsyncStream<AudioLevelFrame>
    let pcmChunkStream: AsyncStream<AudioPCMChunk>

    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var didCancel = false
        var recommendedStopTailDelay: TimeInterval = 0
        var prefersMediaPauseBeforeStartResult = false
        var stopCalledAt: Date?
        var onStartRecording: (@Sendable () -> Void)?
        var result = RecordingResult(
            wavData: Data("RIFFtestWAVEdata".utf8),
            duration: 1.5,
            sampleRate: 16_000,
            byteCount: 48_000
        )
    }

    var recommendedStopTailDelay: TimeInterval {
        get { lock.withLock { $0.recommendedStopTailDelay } }
        set { lock.withLock { $0.recommendedStopTailDelay = newValue } }
    }

    var prefersMediaPauseBeforeStartResult: Bool {
        get { lock.withLock { $0.prefersMediaPauseBeforeStartResult } }
        set { lock.withLock { $0.prefersMediaPauseBeforeStartResult = newValue } }
    }

    var stopCalledAt: Date? {
        lock.withLock { $0.stopCalledAt }
    }

    var onStartRecording: (@Sendable () -> Void)? {
        get { lock.withLock { $0.onStartRecording } }
        set { lock.withLock { $0.onStartRecording = newValue } }
    }

    var didCancel: Bool {
        lock.withLock { $0.didCancel }
    }

    init() {
        var lvlCont: AsyncStream<AudioLevelFrame>.Continuation!
        self.audioLevelStream = AsyncStream { lvlCont = $0 }
        self.levelContinuation = lvlCont

        var pcmCont: AsyncStream<AudioPCMChunk>.Continuation!
        self.pcmChunkStream = AsyncStream { pcmCont = $0 }
        self.pcmContinuation = pcmCont
    }

    func emitLevel(_ frame: AudioLevelFrame) {
        levelContinuation.yield(frame)
    }

    func emitPCM(_ chunk: AudioPCMChunk) {
        pcmContinuation.yield(chunk)
    }

    func availableInputDevices() async -> [AudioDeviceInfo] {
        [AudioDeviceInfo(uid: "mock-mic", name: "Mock Mic", isDefault: true)]
    }

    func prefersMediaPauseBeforeStart(deviceUID _: String?) -> Bool {
        lock.withLock { $0.prefersMediaPauseBeforeStartResult }
    }

    func startRecording(deviceUID: String?) async throws {
        let hook = lock.withLock {
            $0.didCancel = false
            return $0.onStartRecording
        }
        hook?()
    }

    func stopRecording() async throws -> RecordingResult {
        lock.withLock { state in
            state.stopCalledAt = Date()
            return state.result
        }
    }

    func cancelRecording() async {
        lock.withLock { $0.didCancel = true }
    }
}

private final class MockHotkeyMonitorService: HotkeyMonitoringServicing, @unchecked Sendable {
    let eventStream: AsyncStream<HotkeyEvent>
    private let continuation: AsyncStream<HotkeyEvent>.Continuation

    init() {
        var cont: AsyncStream<HotkeyEvent>.Continuation!
        self.eventStream = AsyncStream { cont = $0 }
        self.continuation = cont
    }

    func start() async throws {}
    func stop() async {}
    func updateConfiguration(_ settings: AppSettings) async {}
    func currentPermissions() async -> PermissionSnapshot {
        PermissionSnapshot(microphone: true, accessibility: true, inputMonitoring: true)
    }
}

private final class MockPasteController: PasteControlling, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var nextOutcome: DeliveryOutcome = .pasted
        var deliveredTexts: [String] = []
    }

    var nextOutcome: DeliveryOutcome {
        get { lock.withLock { $0.nextOutcome } }
        set { lock.withLock { $0.nextOutcome = newValue } }
    }

    var deliveredTexts: [String] {
        lock.withLock { $0.deliveredTexts }
    }

    func deliver(text: String, restoreClipboard: Bool) async -> DeliveryOutcome {
        lock.withLock {
            $0.deliveredTexts.append(text)
            return $0.nextOutcome
        }
    }
}

private final class MockVoiceGatewayClient: VoiceGatewayClientProtocol, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var nextResult: Result<STTResult, Error> = .success(STTResult(text: "ok", provider: nil, latencyMs: 50))
        var transcribeCalls = 0
        var lastWAVData: Data?
    }

    var nextResult: Result<STTResult, Error> {
        get { lock.withLock { $0.nextResult } }
        set { lock.withLock { $0.nextResult = newValue } }
    }

    var transcribeCalls: Int {
        lock.withLock { $0.transcribeCalls }
    }

    var lastWAVData: Data? {
        lock.withLock { $0.lastWAVData }
    }

    func transcribe(wavData: Data, settings: AppSettings, apiKey: String?) async throws -> STTResult {
        let result = lock.withLock { state -> Result<STTResult, Error> in
            state.transcribeCalls += 1
            state.lastWAVData = wavData
            return state.nextResult
        }
        return try result.get()
    }

    func testConnection(baseURL: String, apiKey: String?) async -> GatewayHealthResult {
        GatewayHealthResult(reachable: true, statusCode: 200, detail: "ok", latencyMs: 12)
    }
}

private final class MockRealtimeSession: RealtimeTranscriptionSessionProtocol, @unchecked Sendable {
    let events: AsyncStream<RealtimeTranscriptEvent>
    private let continuation: AsyncStream<RealtimeTranscriptEvent>.Continuation
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var receivedChunks: [Data] = []
        var finishText: String = ""
        var finishError: Error?
        var didCancel = false
    }

    var receivedChunks: [Data] { lock.withLock { $0.receivedChunks } }
    var didCancel: Bool { lock.withLock { $0.didCancel } }

    var finishText: String {
        get { lock.withLock { $0.finishText } }
        set { lock.withLock { $0.finishText = newValue } }
    }

    var finishError: Error? {
        get { lock.withLock { $0.finishError } }
        set { lock.withLock { $0.finishError = newValue } }
    }

    init() {
        var cont: AsyncStream<RealtimeTranscriptEvent>.Continuation!
        self.events = AsyncStream { cont = $0 }
        self.continuation = cont
    }

    func emit(_ event: RealtimeTranscriptEvent) {
        continuation.yield(event)
    }

    func sendAudioChunk(_ pcm16Data: Data) async throws {
        lock.withLock { $0.receivedChunks.append(pcm16Data) }
    }

    func commitAndFinish() async throws -> String {
        let (text, err) = lock.withLock { ($0.finishText, $0.finishError) }
        if let err { throw err }
        return text
    }

    func cancel() async {
        lock.withLock { $0.didCancel = true }
        continuation.finish()
    }
}

private final class MockRealtimeTranscriptionClient: RealtimeTranscriptionClientProtocol, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var nextSession: MockRealtimeSession?
        var openError: Error?
    }

    var nextSession: MockRealtimeSession? {
        get { lock.withLock { $0.nextSession } }
        set { lock.withLock { $0.nextSession = newValue } }
    }

    var openError: Error? {
        get { lock.withLock { $0.openError } }
        set { lock.withLock { $0.openError = newValue } }
    }

    func openSession(settings: AppSettings, apiKey: String?) async throws -> any RealtimeTranscriptionSessionProtocol {
        let (session, err) = lock.withLock { ($0.nextSession, $0.openError) }
        if let err { throw err }
        return session ?? MockRealtimeSession()
    }
}

private final class MockLLMRewriteClient: LLMRewriteClientProtocol, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var nextRewriteResult: Result<String, Error> = .success("")
        var rewriteCalls = 0
    }

    var nextRewriteResult: Result<String, Error> {
        get { lock.withLock { $0.nextRewriteResult } }
        set { lock.withLock { $0.nextRewriteResult = newValue } }
    }

    var rewriteCalls: Int {
        lock.withLock { $0.rewriteCalls }
    }

    func rewrite(text: String, settings: AppSettings, apiKey: String?) async throws -> String {
        let result = lock.withLock { state -> Result<String, Error> in
            state.rewriteCalls += 1
            return state.nextRewriteResult
        }
        return try result.get()
    }

    func testConnection(settings: AppSettings, apiKey: String?) async throws -> String {
        "今天测试一下语音输入系统。"
    }
}

private final class InMemoryKeychainStore: KeychainStoring, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [SecretKeyKind: String]())

    func read(key: SecretKeyKind) throws -> String? {
        lock.withLock { $0[key] }
    }

    func save(_ value: String, for key: SecretKeyKind) throws {
        lock.withLock { $0[key] = value }
    }

    func delete(key: SecretKeyKind) throws {
        lock.withLock { _ = $0.removeValue(forKey: key) }
    }
}

private final class InMemorySettingsStore: SettingsStoring, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: AppSettings.default)

    var stored: AppSettings {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }

    func load() -> AppSettings {
        lock.withLock { $0 }
    }

    func save(_ settings: AppSettings) {
        lock.withLock { $0 = settings }
    }
}

private actor InMemoryHistoryStore: HistoryStoring {
    private var entries: [TranscriptEntry] = []

    func loadEntries() async throws -> [TranscriptEntry] {
        entries
    }

    func append(_ entry: TranscriptEntry) async throws {
        entries.insert(entry, at: 0)
    }

    func delete(id: UUID) async throws {
        entries.removeAll { $0.id == id }
    }

    func clearAll() async throws {
        entries.removeAll()
    }
}

private final class MockAppUpdateService: AppUpdateServicing, @unchecked Sendable {
    let currentVersionString: String = "0.1.1"
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var nextCheckResult: Result<AppUpdateRelease?, Error> = .success(nil)
        var installCalls = 0
    }

    var nextCheckResult: Result<AppUpdateRelease?, Error> {
        get { lock.withLock { $0.nextCheckResult } }
        set { lock.withLock { $0.nextCheckResult = newValue } }
    }

    var installCalls: Int {
        lock.withLock { $0.installCalls }
    }

    func checkLatestRelease() async throws -> AppUpdateRelease? {
        try lock.withLock { $0.nextCheckResult }.get()
    }

    func downloadAndInstall(
        release: AppUpdateRelease,
        onProgress: @escaping @Sendable (Double) -> Void,
        onStage: @escaping @Sendable (String) -> Void
    ) async throws {
        lock.withLock { $0.installCalls += 1 }
        onProgress(0.5)
        try await Task.sleep(for: .milliseconds(10))
        onStage("正在替换应用并重启…")
    }
}

private final class MockMediaPlaybackController: MediaPlaybackControlling, @unchecked Sendable {
    private struct State: Sendable {
        var pauseReturnValue = false
        var pauseDelayMilliseconds: UInt64 = 0
        var pauseFinishedAt: TimeInterval?
        var pauseCalls = 0
        var pauseWaitForSilenceFlags: [Bool] = []
        var resumeDelays: [UInt64] = []
        var cancelCalls = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var pauseReturnValue: Bool {
        get { lock.withLock { $0.pauseReturnValue } }
        set { lock.withLock { $0.pauseReturnValue = newValue } }
    }

    var pauseDelayMilliseconds: UInt64 {
        get { lock.withLock { $0.pauseDelayMilliseconds } }
        set { lock.withLock { $0.pauseDelayMilliseconds = newValue } }
    }

    var pauseFinishedAt: TimeInterval? {
        lock.withLock { $0.pauseFinishedAt }
    }

    var pauseCalls: Int {
        lock.withLock { $0.pauseCalls }
    }

    var pauseWaitForSilenceFlags: [Bool] {
        lock.withLock { $0.pauseWaitForSilenceFlags }
    }

    var resumeDelays: [UInt64] {
        lock.withLock { $0.resumeDelays }
    }

    var cancelCalls: Int {
        lock.withLock { $0.cancelCalls }
    }

    func pauseIfPlaying(waitForSilence: Bool) async -> Bool {
        let (delayMs, returnValue) = lock.withLock { state -> (UInt64, Bool) in
            state.pauseCalls += 1
            state.pauseWaitForSilenceFlags.append(waitForSilence)
            return (state.pauseDelayMilliseconds, state.pauseReturnValue)
        }
        if waitForSilence && delayMs > 0 {
            try? await Task.sleep(for: .milliseconds(delayMs))
        }
        lock.withLock { $0.pauseFinishedAt = ProcessInfo.processInfo.systemUptime }
        return returnValue
    }

    func resumeIfPaused(afterDelayMilliseconds delayMs: UInt64) async {
        lock.withLock { $0.resumeDelays.append(delayMs) }
    }

    func cancelPendingResume() async {
        lock.withLock { $0.cancelCalls += 1 }
    }
}

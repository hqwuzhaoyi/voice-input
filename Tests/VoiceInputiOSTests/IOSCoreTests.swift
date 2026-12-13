import AVFoundation
import Foundation
import XCTest
@testable import VoiceInputiOS

final class IOSCoreTests: XCTestCase {
    private var defaultsSuiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "com.shawn.voiceinput.ios.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: defaultsSuiteName)!
    }

    override func tearDown() {
        if let defaultsSuiteName {
            UserDefaults().removePersistentDomain(forName: defaultsSuiteName)
        }
        testDefaults = nil
        defaultsSuiteName = nil
        super.tearDown()
    }

    func testSharedDictationIPCSnapshotRoundTripAndConsumePendingText() {
        let entryID = UUID()
        let snapshot = DictationIPCSnapshot(
            phase: .ready,
            sessionActive: true,
            liveTranscript: "测试中",
            pendingInsertText: "这是插入键盘的转写结果。",
            pendingInsertID: entryID,
            lastError: nil,
            updatedAt: Date(timeIntervalSince1970: 1_765_000_000),
            audioLevel: 0.75
        )

        SharedDictationIPC.saveSnapshot(snapshot, to: testDefaults)
        let loaded = SharedDictationIPC.loadSnapshot(from: testDefaults)
        XCTAssertEqual(loaded.phase, .ready)
        XCTAssertTrue(loaded.sessionActive)
        XCTAssertEqual(loaded.pendingInsertText, "这是插入键盘的转写结果。")
        XCTAssertEqual(loaded.pendingInsertID, entryID)

        let mismatched = SharedDictationIPC.consumePendingInsertText(matchingID: UUID(), in: testDefaults)
        XCTAssertNil(mismatched)

        let consumed = SharedDictationIPC.consumePendingInsertText(matchingID: entryID, in: testDefaults)
        XCTAssertEqual(consumed, "这是插入键盘的转写结果。")
        XCTAssertNil(SharedDictationIPC.loadSnapshot(from: testDefaults).pendingInsertText)
    }

    func testIOSHostBundleATSConfigurationAllowsTailscaleHTTP() throws {
        let info = try XCTUnwrap(Bundle(for: IOSVoiceCoordinator.self).infoDictionary)
        let ats = try XCTUnwrap(info["NSAppTransportSecurity"] as? [String: Any])
        XCTAssertEqual(ats["NSAllowsArbitraryLoads"] as? Bool, true)
        XCTAssertNil(
            ats["NSAllowsLocalNetworking"],
            "NSAllowsLocalNetworking must stay unset so iOS honors NSAllowsArbitraryLoads for Tailscale CGNAT IPs."
        )
    }

    @MainActor
    func testIOSVoiceCoordinatorHTTPAndPolishFlowUpdatesHistoryAndIPC() async {
        let audio = MockIOSAudioService()
        let gateway = MockIOSGatewayClient(result: STTResult(text: "你好 voice-gateway", provider: "gemini", latencyMs: 120))
        let realtime = MockIOSRealtimeClient(session: MockIOSRealtimeSession(events: [], committedText: ""))
        let llm = MockIOSLLMClient(rewritten: "你好，voice-gateway。")
        let keychain = InMemoryIOSKeychain()
        let settingsStore = InMemoryIOSSettingsStore(initial: AppSettings(
            transcriptionMode: .batchHTTP,
            enableLLMRewrite: true
        ))
        let historyStore = InMemoryIOSHistoryStore()

        let coordinator = IOSVoiceCoordinator(
            audioService: audio,
            gatewayClient: gateway,
            realtimeClient: realtime,
            llmClient: llm,
            keychain: keychain,
            settingsStore: settingsStore,
            historyStore: historyStore,
            ipcDefaults: testDefaults,
            enableSystemSideEffects: false
        )

        await coordinator.startRecording()
        XCTAssertTrue(coordinator.isRecording)

        await coordinator.stopRecording()

        guard case .success(let entry) = coordinator.state else {
            return XCTFail("Expected success state, got \(coordinator.state)")
        }
        XCTAssertEqual(entry.rawText, "你好 voice-gateway")
        XCTAssertEqual(entry.finalText, "你好，voice-gateway。")
        XCTAssertTrue(entry.wasPolished)
        XCTAssertEqual(coordinator.history.count, 1)

        let snapshot = SharedDictationIPC.loadSnapshot(from: testDefaults)
        XCTAssertEqual(snapshot.phase, .ready)
        XCTAssertEqual(snapshot.pendingInsertText, "你好，voice-gateway。")
        XCTAssertEqual(snapshot.pendingInsertID, entry.id)
    }

    @MainActor
    func testIOSVoiceCoordinatorRealtimeFallsBackToHTTPOnCommitError() async {
        let audio = MockIOSAudioService()
        let gateway = MockIOSGatewayClient(result: STTResult(text: "HTTP 兜底结果", provider: "openai", latencyMs: 90))
        let realtime = MockIOSRealtimeClient(
            session: MockIOSRealtimeSession(
                events: [.connected],
                committedText: "",
                commitError: VoiceInputError.realtimeConnectionFailed("socket dropped")
            )
        )
        let llm = MockIOSLLMClient(rewritten: "")
        let keychain = InMemoryIOSKeychain()
        let settingsStore = InMemoryIOSSettingsStore(initial: AppSettings(
            transcriptionMode: .realtimeWS,
            realtimeFallbackToHTTP: true,
            enableLLMRewrite: false
        ))
        let historyStore = InMemoryIOSHistoryStore()

        let coordinator = IOSVoiceCoordinator(
            audioService: audio,
            gatewayClient: gateway,
            realtimeClient: realtime,
            llmClient: llm,
            keychain: keychain,
            settingsStore: settingsStore,
            historyStore: historyStore,
            ipcDefaults: testDefaults,
            enableSystemSideEffects: false
        )

        await coordinator.startRecording()
        try? await Task.sleep(for: .milliseconds(30))
        await coordinator.stopRecording()

        guard case .success(let entry) = coordinator.state else {
            return XCTFail("Expected fallback success state, got \(coordinator.state)")
        }
        XCTAssertEqual(entry.finalText, "HTTP 兜底结果")
        XCTAssertEqual(entry.mode, .batchHTTP)
    }

    func testAutoReturnAfterInsertDefaultsTrueAndDecodesLegacyJSON() throws {
        XCTAssertTrue(AppSettings.default.autoReturnAfterInsert)

        let legacyJSON = """
        {"gatewayBaseURL":"http://127.0.0.1:8091","sttModel":"whisper-1"}
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.autoReturnAfterInsert)
    }

    func testDictationIPCSnapshotRoundTripsLevelsAndDecodesLegacyJSON() throws {
        let levels: [Float] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9]
        let snapshot = DictationIPCSnapshot(
            phase: .recording,
            sessionActive: true,
            liveTranscript: "正在说话",
            audioLevel: 0.9,
            audioLevels: levels,
            duration: 3.5,
            isRealtimeConnected: true,
            isPolishing: true
        )
        SharedDictationIPC.saveSnapshot(snapshot, to: testDefaults)
        let loaded = SharedDictationIPC.loadSnapshot(from: testDefaults)
        XCTAssertEqual(loaded.audioLevels, levels)
        XCTAssertEqual(loaded.duration, 3.5, accuracy: 0.001)
        XCTAssertTrue(loaded.isRealtimeConnected)
        XCTAssertTrue(loaded.isPolishing)

        let legacyJSON = """
        {"phase":"idle","sessionActive":false,"liveTranscript":"","updatedAt":0,"audioLevel":0.2}
        """
        let legacyDecoded = try JSONDecoder().decode(DictationIPCSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacyDecoded.audioLevels.count, 9)
        XCTAssertFalse(legacyDecoded.isRealtimeConnected)
        XCTAssertFalse(legacyDecoded.isPolishing)
    }

    func testFormatInsertTextAutoReturnBehavior() {
        XCTAssertEqual(SharedDictationIPC.formatInsertText("你好", autoReturn: true), "你好\n")
        XCTAssertEqual(SharedDictationIPC.formatInsertText("你好\n", autoReturn: true), "你好\n")
        XCTAssertEqual(SharedDictationIPC.formatInsertText("你好", autoReturn: false), "你好")
    }

    @MainActor
    func testIOSVoiceCoordinatorTransitionsThroughStartingBeforeRecording() async {
        let gatedAudio = GatedStartIOSAudioService()
        let coordinator = IOSVoiceCoordinator(
            audioService: gatedAudio,
            gatewayClient: MockIOSGatewayClient(result: STTResult(text: "ok", provider: "test", latencyMs: 10)),
            realtimeClient: MockIOSRealtimeClient(session: MockIOSRealtimeSession(events: [], committedText: "")),
            llmClient: MockIOSLLMClient(rewritten: ""),
            keychain: InMemoryIOSKeychain(),
            settingsStore: InMemoryIOSSettingsStore(initial: AppSettings(transcriptionMode: .batchHTTP, enableLLMRewrite: false)),
            historyStore: InMemoryIOSHistoryStore(),
            ipcDefaults: testDefaults,
            enableSystemSideEffects: false
        )

        let startTask = Task { await coordinator.startRecording() }
        await gatedAudio.waitUntilStartEntered()

        XCTAssertEqual(coordinator.state, .starting)
        XCTAssertTrue(coordinator.isStarting)
        XCTAssertEqual(SharedDictationIPC.loadSnapshot(from: testDefaults).phase, .starting)

        gatedAudio.resumeStart()
        await startTask.value

        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(SharedDictationIPC.loadSnapshot(from: testDefaults).phase, .recording)
    }

    @MainActor
    func testIOSVoiceCoordinatorCancelDuringStartingAbortsCleanly() async {
        let gatedAudio = GatedStartIOSAudioService()
        let coordinator = IOSVoiceCoordinator(
            audioService: gatedAudio,
            gatewayClient: MockIOSGatewayClient(result: STTResult(text: "ok", provider: "test", latencyMs: 10)),
            realtimeClient: MockIOSRealtimeClient(session: MockIOSRealtimeSession(events: [], committedText: "")),
            llmClient: MockIOSLLMClient(rewritten: ""),
            keychain: InMemoryIOSKeychain(),
            settingsStore: InMemoryIOSSettingsStore(initial: AppSettings(transcriptionMode: .batchHTTP, enableLLMRewrite: false)),
            historyStore: InMemoryIOSHistoryStore(),
            ipcDefaults: testDefaults,
            enableSystemSideEffects: false
        )

        let startTask = Task { await coordinator.startRecording() }
        await gatedAudio.waitUntilStartEntered()
        XCTAssertEqual(coordinator.state, .starting)

        await coordinator.cancelRecording()
        XCTAssertEqual(coordinator.state, .idle)

        gatedAudio.resumeStart()
        await startTask.value

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertGreaterThanOrEqual(gatedAudio.cancelCallCount, 1)
    }

    func testIOSSpectrumAnalyzerSeparatesLowAndHighVoiceFrequencies() throws {
        let sampleRate = 48_000.0
        let lowAnalyzer = IOSSpectrumAnalyzer(sampleRate: sampleRate)
        let highAnalyzer = IOSSpectrumAnalyzer(sampleRate: sampleRate)

        let lowBuffer = try makeSinePCMBuffer(frequencyHz: 250, sampleRate: sampleRate, frameCount: 512, amplitude: 0.063)
        let highBuffer = try makeSinePCMBuffer(frequencyHz: 2500, sampleRate: sampleRate, frameCount: 512, amplitude: 0.063)

        let lowFrame = lowAnalyzer.analyze(buffer: lowBuffer, duration: 0.5)
        let highFrame = highAnalyzer.analyze(buffer: highBuffer, duration: 0.5)

        let lowPeak = try XCTUnwrap(lowFrame.bands.enumerated().max(by: { $0.element < $1.element }))
        let highPeak = try XCTUnwrap(highFrame.bands.enumerated().max(by: { $0.element < $1.element }))

        XCTAssertGreaterThan(lowPeak.element, 0.2)
        XCTAssertGreaterThan(highPeak.element, 0.2)
        XCTAssertLessThan(lowPeak.offset, highPeak.offset)
    }

    func testDictationIPCSnapshotRoundTripsStartingAndErrorStates() {
        let startingSnapshot = DictationIPCSnapshot(phase: .starting, sessionActive: true)
        SharedDictationIPC.saveSnapshot(startingSnapshot, to: testDefaults)
        XCTAssertEqual(SharedDictationIPC.loadSnapshot(from: testDefaults).phase, .starting)

        let errorSnapshot = DictationIPCSnapshot(
            phase: .error,
            sessionActive: true,
            lastError: "录音过短，请再试一次"
        )
        SharedDictationIPC.saveSnapshot(errorSnapshot, to: testDefaults)
        let loadedError = SharedDictationIPC.loadSnapshot(from: testDefaults)
        XCTAssertEqual(loadedError.phase, .error)
        XCTAssertEqual(loadedError.lastError, "录音过短，请再试一次")
    }

    @MainActor
    func testIOSVoiceCoordinatorPingUpdatesIPCTimestampAndPreservesSessionState() async {
        let audio = GatedStartIOSAudioService()
        let coordinator = IOSVoiceCoordinator(
            audioService: audio,
            gatewayClient: MockIOSGatewayClient(result: STTResult(text: "ok", provider: "test", latencyMs: 10)),
            realtimeClient: MockIOSRealtimeClient(session: MockIOSRealtimeSession(events: [], committedText: "")),
            llmClient: MockIOSLLMClient(rewritten: ""),
            keychain: InMemoryIOSKeychain(),
            settingsStore: InMemoryIOSSettingsStore(initial: AppSettings(transcriptionMode: .batchHTTP, enableLLMRewrite: false)),
            historyStore: InMemoryIOSHistoryStore(),
            ipcDefaults: testDefaults,
            enableSystemSideEffects: false
        )
        coordinator.isBackgroundSessionActive = true

        let staleDate = Date(timeIntervalSince1970: 1_700_000_000)
        SharedDictationIPC.saveSnapshot(
            DictationIPCSnapshot(phase: .idle, sessionActive: true, updatedAt: staleDate),
            to: testDefaults
        )

        await coordinator.handleHostPing()

        let refreshed = SharedDictationIPC.loadSnapshot(from: testDefaults)
        XCTAssertEqual(refreshed.phase, .idle)
        XCTAssertTrue(refreshed.sessionActive)
        XCTAssertGreaterThan(refreshed.updatedAt, staleDate)

        // When backed by an actual IOSAudioRecordingService whose engine is not running,
        // handleHostPing reconciles stale sessionActive back to false.
        let realAudio = IOSAudioRecordingService()
        let reconciledCoordinator = IOSVoiceCoordinator(
            audioService: realAudio,
            backgroundAudioController: realAudio,
            gatewayClient: MockIOSGatewayClient(result: STTResult(text: "ok", provider: "test", latencyMs: 10)),
            realtimeClient: MockIOSRealtimeClient(session: MockIOSRealtimeSession(events: [], committedText: "")),
            llmClient: MockIOSLLMClient(rewritten: ""),
            keychain: InMemoryIOSKeychain(),
            settingsStore: InMemoryIOSSettingsStore(initial: AppSettings(transcriptionMode: .batchHTTP, enableLLMRewrite: false)),
            historyStore: InMemoryIOSHistoryStore(),
            ipcDefaults: testDefaults,
            enableSystemSideEffects: false
        )
        reconciledCoordinator.isBackgroundSessionActive = true

        await reconciledCoordinator.handleHostPing()

        XCTAssertFalse(reconciledCoordinator.isBackgroundSessionActive)
        XCTAssertFalse(SharedDictationIPC.loadSnapshot(from: testDefaults).sessionActive)
    }

    func testIOSSpectrumAnalyzerResetClearsSmoothedState() throws {
        let sampleRate = 48_000.0
        let analyzer = IOSSpectrumAnalyzer(sampleRate: sampleRate)
        let activeBuffer = try makeSinePCMBuffer(frequencyHz: 800, sampleRate: sampleRate, frameCount: 512, amplitude: 0.1)
        let activeFrame = analyzer.analyze(buffer: activeBuffer, duration: 0.25)
        XCTAssertGreaterThan(activeFrame.rms, 0.2)
        XCTAssertGreaterThan(activeFrame.bands.max() ?? 0, 0.2)

        analyzer.reset()

        let silentBuffer = try makeSinePCMBuffer(frequencyHz: 800, sampleRate: sampleRate, frameCount: 512, amplitude: 0)
        let resetFrame = analyzer.analyze(buffer: silentBuffer, duration: 0.0)
        XCTAssertEqual(resetFrame.rms, 0, accuracy: 0.0001)
        XCTAssertTrue(resetFrame.bands.allSatisfy { $0 == 0 })
    }

    func testKeyboardDraftBufferInsertDeleteAndHorizontalCursor() {
        var buffer = KeyboardDraftBuffer()
        XCTAssertTrue(buffer.isEmpty)

        buffer.insert("今天测试语音")
        XCTAssertEqual(buffer.characterCount, 6)
        XCTAssertEqual(buffer.textBeforeCursor, "今天测试语音")
        XCTAssertEqual(buffer.textAfterCursor, "")

        XCTAssertTrue(buffer.moveHorizontal(by: -2))
        XCTAssertEqual(buffer.textBeforeCursor, "今天测试")
        XCTAssertEqual(buffer.textAfterCursor, "语音")

        buffer.insert("实时")
        XCTAssertEqual(buffer.text, "今天测试实时语音")
        XCTAssertEqual(buffer.textBeforeCursor, "今天测试实时")

        XCTAssertTrue(buffer.deleteBackward())
        XCTAssertEqual(buffer.text, "今天测试实语音")

        XCTAssertFalse(buffer.moveHorizontal(by: 50) == false && buffer.cursorOffset != buffer.characterCount)
        XCTAssertEqual(buffer.cursorOffset, buffer.characterCount)
        XCTAssertFalse(buffer.moveHorizontal(by: 1))

        let committed = buffer.takeAllForCommit()
        XCTAssertEqual(committed, "今天测试实语音")
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertFalse(buffer.deleteBackward())
    }

    func testKeyboardDraftBufferVerticalLineNavigationPreservesColumn() {
        var buffer = KeyboardDraftBuffer()
        buffer.insert("abcdef\nxy\n123456")
        // Cursor at end of line 3 ("123456", col 7 -> offset after "123456")
        XCTAssertEqual(buffer.lineAndColumn.line, 3)
        XCTAssertEqual(buffer.lineAndColumn.column, 7)

        XCTAssertTrue(buffer.moveHorizontal(by: -2)) // "1234|56" -> col 5
        XCTAssertEqual(buffer.textBeforeCursor.hasSuffix("1234"), true)

        // Move up into shorter line 2 ("xy"): clamps to end of "xy", preserving preferredColumn=4
        XCTAssertTrue(buffer.moveVertical(byLines: -1))
        XCTAssertEqual(buffer.lineAndColumn.line, 2)
        XCTAssertEqual(buffer.textBeforeCursor, "abcdef\nxy")

        // Move up again into longer line 1 ("abcdef"): restores preferredColumn=4 ("abcd|ef")
        XCTAssertTrue(buffer.moveVertical(byLines: -1))
        XCTAssertEqual(buffer.lineAndColumn.line, 1)
        XCTAssertEqual(buffer.textBeforeCursor, "abcd")
        XCTAssertEqual(buffer.textAfterCursor, "ef\nxy\n123456")

        // Move down twice returns cleanly via line 2 to col 5 ("1234|56")
        XCTAssertTrue(buffer.moveVertical(byLines: 1))
        XCTAssertEqual(buffer.lineAndColumn.line, 2)
        XCTAssertTrue(buffer.moveVertical(byLines: 1))
        XCTAssertEqual(buffer.lineAndColumn.line, 3)
        XCTAssertEqual(buffer.textAfterCursor, "56")
    }

    func testHostCursorNavigatorComputesUTF16SafeVerticalAndHorizontalOffsets() {
        // Surrogate pair emoji at end of before context ("Hi😀") and start of after ("🎉ok")
        let beforeEmoji = "Hi😀"
        let afterEmoji = "🎉ok"
        XCTAssertEqual(
            HostCursorNavigator.horizontalUTF16Offset(before: beforeEmoji, after: afterEmoji, moveLeft: true),
            -2
        )
        XCTAssertEqual(
            HostCursorNavigator.horizontalUTF16Offset(before: beforeEmoji, after: afterEmoji, moveLeft: false),
            2
        )
        XCTAssertEqual(HostCursorNavigator.horizontalUTF16Offset(before: "", after: "abc", moveLeft: true), 0)
        XCTAssertEqual(HostCursorNavigator.horizontalUTF16Offset(before: "abc", after: "", moveLeft: false), 0)

        // Vertical jump across explicit lines preserving column offset
        let beforeMulti = "abcdef\nxy"
        let afterMulti = "z\n12345"
        // Currently at line 2 col 2 ("xy|z"); moving up jumps to "ab|cdef" -> backward offset = 4("cdef"[2..]) + 1(\n) + 2("xy") = -7
        XCTAssertEqual(
            HostCursorNavigator.verticalUTF16Offset(before: beforeMulti, after: afterMulti, moveUp: true),
            -7
        )
        // Moving down jumps to "12|345" -> forward offset = 1("z") + 1(\n) + 2("12") = +4
        XCTAssertEqual(
            HostCursorNavigator.verticalUTF16Offset(before: beforeMulti, after: afterMulti, moveUp: false),
            4
        )
    }

    @MainActor
    func testIOSVoiceCoordinatorReloadSharedSettingsPicksUpKeyboardUpdates() {
        let store = InMemoryIOSSettingsStore(
            initial: AppSettings(transcriptionMode: .batchHTTP, enableLLMRewrite: false)
        )
        let coordinator = IOSVoiceCoordinator(
            audioService: GatedStartIOSAudioService(),
            gatewayClient: MockIOSGatewayClient(result: STTResult(text: "ok", provider: "test", latencyMs: 10)),
            realtimeClient: MockIOSRealtimeClient(session: MockIOSRealtimeSession(events: [], committedText: "")),
            llmClient: MockIOSLLMClient(rewritten: ""),
            keychain: InMemoryIOSKeychain(),
            settingsStore: store,
            historyStore: InMemoryIOSHistoryStore(),
            ipcDefaults: testDefaults,
            enableSystemSideEffects: false
        )

        XCTAssertEqual(coordinator.settings.transcriptionMode, .batchHTTP)
        XCTAssertFalse(coordinator.settings.enableLLMRewrite)

        var updated = store.load()
        updated.transcriptionMode = .realtimeWS
        updated.enableLLMRewrite = true
        store.save(updated)

        coordinator.reloadSharedSettings()

        XCTAssertEqual(coordinator.settings.transcriptionMode, .realtimeWS)
        XCTAssertTrue(coordinator.settings.enableLLMRewrite)
    }

    func testIOSAudioCapturePipelineRebuildsConvertersOnSampleRateChange() throws {
        let format48k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pipeline = try IOSAudioCapturePipeline(inputFormat: format48k)

        for _ in 0..<5 {
            let buffer = try makeSinePCMBuffer(frequencyHz: 440, sampleRate: 48_000, frameCount: 4_800, amplitude: 0.4)
            _ = pipeline.processBuffer(buffer, elapsed: 0.5, shouldEmitLevel: false)
        }
        XCTAssertTrue(pipeline.inputSignature.matches(sampleRate: 48_000))

        for _ in 0..<5 {
            let buffer = try makeSinePCMBuffer(frequencyHz: 440, sampleRate: 16_000, frameCount: 1_600, amplitude: 0.4)
            _ = pipeline.processBuffer(buffer, elapsed: 1.0, shouldEmitLevel: false)
        }
        XCTAssertTrue(pipeline.inputSignature.matches(sampleRate: 16_000))

        let flushed = pipeline.flushAndReset()
        XCTAssertTrue(flushed.hasAudibleSignal)
        XCTAssertGreaterThan(flushed.pcm16kData.count, 16_000)

        let tailSamples: [Int16] = flushed.pcm16kData.withUnsafeBytes { raw in
            let all = Array(raw.bindMemory(to: Int16.self))
            let tailCount = min(6_400, all.count / 2)
            return Array(all.suffix(tailCount))
        }
        var zeroCrossings = 0
        for i in 1..<tailSamples.count where tailSamples[i - 1] <= 0 && tailSamples[i] > 0 {
            zeroCrossings += 1
        }
        let tailDuration = Double(tailSamples.count) / 16_000.0
        let estimatedHz = Double(zeroCrossings) / tailDuration
        XCTAssertEqual(estimatedHz, 440.0, accuracy: 30.0)
    }

    func testIOSAudioCapturePipelineResetClearsConverterResidueBetweenCaptures() throws {
        let format48k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pipeline = try IOSAudioCapturePipeline(inputFormat: format48k)

        for _ in 0..<4 {
            let active = try makeSinePCMBuffer(frequencyHz: 440, sampleRate: 48_000, frameCount: 4_800, amplitude: 0.5)
            _ = pipeline.processBuffer(active, elapsed: 0.4, shouldEmitLevel: false)
        }
        let first = pipeline.flushAndReset()
        XCTAssertTrue(first.hasAudibleSignal)

        for _ in 0..<4 {
            let silent = try makeSinePCMBuffer(frequencyHz: 440, sampleRate: 48_000, frameCount: 4_800, amplitude: 0)
            _ = pipeline.processBuffer(silent, elapsed: 0.4, shouldEmitLevel: false)
        }
        let second = pipeline.flushAndReset()
        XCTAssertFalse(second.hasAudibleSignal)
        XCTAssertEqual(second.maxPCM16kAbsSample, 0)
    }

    func testIOSAudioCapturePipelineTriggersSilentRecoveryAndDistinguishesRoomNoise() throws {
        let format48k = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pipeline = try IOSAudioCapturePipeline(inputFormat: format48k)

        for idx in 1...13 {
            let zeroBuffer = try makeSinePCMBuffer(frequencyHz: 440, sampleRate: 48_000, frameCount: 4_800, amplitude: 0)
            let out = pipeline.processBuffer(zeroBuffer, elapsed: Double(idx) * 0.1, shouldEmitLevel: false)
            if idx == IOSAudioCapturePipeline.sustainedZeroBufferThreshold {
                XCTAssertTrue(out.shouldAttemptSilentRecovery)
            } else {
                XCTAssertFalse(out.shouldAttemptSilentRecovery)
            }
        }

        let silentFlush = pipeline.flushAndReset()
        XCTAssertFalse(silentFlush.hasAudibleSignal)

        for _ in 0..<4 {
            let roomNoise = try makeSinePCMBuffer(frequencyHz: 200, sampleRate: 48_000, frameCount: 4_800, amplitude: 0.015)
            let out = pipeline.processBuffer(roomNoise, elapsed: 0.4, shouldEmitLevel: false)
            XCTAssertFalse(out.shouldAttemptSilentRecovery)
        }
        let noisyFlush = pipeline.flushAndReset()
        XCTAssertTrue(noisyFlush.hasAudibleSignal)
        XCTAssertGreaterThan(noisyFlush.maxPCM16kAbsSample, IOSAudioCapturePipeline.minimumAudiblePCM16Peak)
    }

    private func makeSinePCMBuffer(
        frequencyHz: Double,
        sampleRate: Double,
        frameCount: Int,
        amplitude: Float
    ) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let channelData = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<frameCount {
            let phase = 2.0 * Double.pi * frequencyHz * (Double(i) / sampleRate)
            channelData[i] = amplitude * Float(sin(phase))
        }
        return buffer
    }
}

// MARK: - Mocks

private final class GatedStartIOSAudioService: AudioRecordingServicing, @unchecked Sendable {
    private let lock = NSLock()
    private var enteredStart = false
    private var startEnteredContinuation: CheckedContinuation<Void, Never>?
    private var gateContinuation: CheckedContinuation<Void, Never>?
    private(set) var cancelCallCount = 0

    var audioLevelStream: AsyncStream<AudioLevelFrame> {
        AsyncStream { $0.finish() }
    }

    var pcmChunkStream: AsyncStream<AudioPCMChunk> {
        AsyncStream { $0.finish() }
    }

    func availableInputDevices() async -> [AudioDeviceInfo] { [] }

    func waitUntilStartEntered() async {
        let alreadyEntered = lock.withLock { enteredStart }
        if alreadyEntered { return }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if enteredStart { return true }
                startEnteredContinuation = continuation
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func resumeStart() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let c = gateContinuation
            gateContinuation = nil
            return c
        }
        cont?.resume()
    }

    func startRecording(deviceUID _: String?) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let notifyCont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                enteredStart = true
                gateContinuation = continuation
                let notify = startEnteredContinuation
                startEnteredContinuation = nil
                return notify
            }
            notifyCont?.resume()
        }
    }

    func stopRecording() async throws -> RecordingResult {
        RecordingResult(wavData: Data(repeating: 0x02, count: 32_044), duration: 1.0, sampleRate: 16_000, byteCount: 32_044)
    }

    func cancelRecording() async {
        lock.withLock {
            cancelCallCount += 1
        }
    }
}

private final class MockIOSAudioService: AudioRecordingServicing, @unchecked Sendable {
    var audioLevelStream: AsyncStream<AudioLevelFrame> {
        AsyncStream { continuation in
            continuation.yield(AudioLevelFrame(rms: 0.4, bands: [Float](repeating: 0.4, count: 9), duration: 0.5))
            continuation.finish()
        }
    }

    var pcmChunkStream: AsyncStream<AudioPCMChunk> {
        AsyncStream { continuation in
            continuation.yield(AudioPCMChunk(pcm16Data: Data(repeating: 0x01, count: 4_800), sampleRate: 24_000))
            continuation.finish()
        }
    }

    func availableInputDevices() async -> [AudioDeviceInfo] { [] }
    func startRecording(deviceUID _: String?) async throws {}
    func stopRecording() async throws -> RecordingResult {
        RecordingResult(wavData: Data(repeating: 0x02, count: 32_044), duration: 1.0, sampleRate: 16_000, byteCount: 32_044)
    }
    func cancelRecording() async {}
}

private final class MockIOSGatewayClient: VoiceGatewayClientProtocol, @unchecked Sendable {
    let result: STTResult
    init(result: STTResult) { self.result = result }

    func transcribe(wavData _: Data, settings _: AppSettings, apiKey _: String?) async throws -> STTResult { result }
    func testConnection(baseURL _: String, apiKey _: String?) async -> GatewayHealthResult {
        GatewayHealthResult(reachable: true, statusCode: 200, detail: "ok", latencyMs: 12)
    }
}

private final class MockIOSRealtimeSession: RealtimeTranscriptionSessionProtocol, @unchecked Sendable {
    let events: AsyncStream<RealtimeTranscriptEvent>
    let committedText: String
    let commitError: Error?

    init(events: [RealtimeTranscriptEvent], committedText: String, commitError: Error? = nil) {
        self.events = AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
        self.committedText = committedText
        self.commitError = commitError
    }

    func sendAudioChunk(_: Data) async throws {}
    func commitAndFinish() async throws -> String {
        if let commitError { throw commitError }
        return committedText
    }
    func cancel() async {}
}

private final class MockIOSRealtimeClient: RealtimeTranscriptionClientProtocol, @unchecked Sendable {
    let session: MockIOSRealtimeSession
    init(session: MockIOSRealtimeSession) { self.session = session }
    func openSession(settings _: AppSettings, apiKey _: String?) async throws -> any RealtimeTranscriptionSessionProtocol { session }
}

private final class MockIOSLLMClient: LLMRewriteClientProtocol, @unchecked Sendable {
    let rewritten: String
    init(rewritten: String) { self.rewritten = rewritten }
    func rewrite(text _: String, settings _: AppSettings, apiKey _: String?) async throws -> String { rewritten }
    func testConnection(settings _: AppSettings, apiKey _: String?) async throws -> String { rewritten }
}

private final class InMemoryIOSKeychain: KeychainStoring, @unchecked Sendable {
    func read(key _: SecretKeyKind) throws -> String? { nil }
    func save(_: String, for _: SecretKeyKind) throws {}
    func delete(key _: SecretKeyKind) throws {}
}

private final class InMemoryIOSSettingsStore: SettingsStoring, @unchecked Sendable {
    var settings: AppSettings
    init(initial: AppSettings) { self.settings = initial }
    func load() -> AppSettings { settings }
    func save(_ settings: AppSettings) { self.settings = settings }
}

private actor InMemoryIOSHistoryStore: HistoryStoring {
    var entries: [TranscriptEntry] = []
    func loadEntries() async throws -> [TranscriptEntry] { entries }
    func append(_ entry: TranscriptEntry) async throws { entries.insert(entry, at: 0) }
    func delete(id: UUID) async throws { entries.removeAll { $0.id == id } }
    func clearAll() async throws { entries.removeAll() }
}

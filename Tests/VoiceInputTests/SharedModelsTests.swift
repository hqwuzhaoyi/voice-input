import XCTest
@testable import VoiceInput

final class SharedModelsTests: XCTestCase {
    func testAppSettingsDefaultsAndPromptAssembly() {
        var settings = AppSettings.default
        XCTAssertEqual(settings.gatewayBaseURL, "http://127.0.0.1:8091")
        XCTAssertEqual(settings.sttModel, "whisper-1")
        XCTAssertEqual(settings.transcriptionMode, .batchHTTP)
        XCTAssertEqual(settings.realtimeModel, "gpt-4o-transcribe")
        XCTAssertTrue(settings.realtimeFallbackToHTTP)
        XCTAssertEqual(settings.language, .auto)
        XCTAssertNil(settings.language.sttParameter)
        XCTAssertTrue(settings.enableFnHoldToTalk)
        XCTAssertTrue(settings.enableFnDoubleTapLock)
        XCTAssertEqual(settings.fallbackShortcut, .none)
        XCTAssertEqual(settings.fallbackMode, .holdToTalk)
        XCTAssertTrue(settings.autoPauseMediaWhileRecording)
        XCTAssertTrue(settings.restoreClipboardAfterPaste)
        XCTAssertTrue(settings.playSoundEffects)
        XCTAssertEqual(settings.hudPosition, .bottomCenter)
        XCTAssertFalse(settings.launchAtLogin)
        XCTAssertFalse(settings.enableLLMRewrite)
        XCTAssertEqual(settings.llmBaseURL, "https://api.openai.com/v1")
        XCTAssertEqual(settings.llmModel, "gpt-4o-mini")
        XCTAssertEqual(settings.llmPreset, .lightClean)
        XCTAssertFalse(settings.airbandEnabled)
        XCTAssertTrue(settings.airbandPrewarmMic)
        XCTAssertTrue(settings.airbandAutoEnableOnConnect)
        XCTAssertTrue(settings.airbandPauseOnSleep)
        XCTAssertFalse(settings.airbandPauseOnScreenLock)
        XCTAssertEqual(settings.airbandIdleTimeout, .tenMinutes)
        XCTAssertTrue(settings.airbandDeferReleaseWhilePlaying)
        XCTAssertFalse(settings.airbandShowMenuBarBadge)
        XCTAssertNil(settings.airbandSelectedOutputUID)
        XCTAssertNil(settings.effectiveSTTPrompt)

        settings.customVocabulary = ["voice-gateway", "  MiniMax ", ""]
        settings.sttPromptSuffix = "使用简体中文标点。"
        XCTAssertEqual(
            settings.effectiveSTTPrompt,
            "常用词汇与专有名词: voice-gateway, MiniMax\n使用简体中文标点。"
        )
    }

    func testAppSettingsCodableRoundTripAndPartialDecode() throws {
        var settings = AppSettings.default
        settings.transcriptionMode = .realtimeWS
        settings.realtimeModel = "gpt-4o-mini-transcribe"
        settings.realtimeFallbackToHTTP = false
        settings.language = .zh
        settings.fallbackShortcut = .keyCombo(keyCode: 49, modifiers: 524288, displayLabel: "⌥Space")
        settings.fallbackMode = .toggle
        settings.enableLLMRewrite = true
        settings.llmPreset = .custom
        settings.llmCustomPrompt = "保持技术名词英文原样。"
        settings.airbandEnabled = true
        settings.airbandPrewarmMic = false
        settings.airbandAutoEnableOnConnect = false
        settings.airbandPauseOnSleep = false
        settings.airbandPauseOnScreenLock = true
        settings.airbandIdleTimeout = .thirtyMinutes
        settings.airbandDeferReleaseWhilePlaying = false
        settings.airbandShowMenuBarBadge = true
        settings.airbandSelectedOutputUID = "AA-BB:output"

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
        XCTAssertEqual(decoded, settings)
        XCTAssertEqual(decoded.transcriptionMode, .realtimeWS)
        XCTAssertEqual(decoded.realtimeModel, "gpt-4o-mini-transcribe")
        XCTAssertFalse(decoded.realtimeFallbackToHTTP)
        XCTAssertEqual(decoded.effectiveLLMSystemPrompt, "保持技术名词英文原样。")
        XCTAssertTrue(decoded.airbandEnabled)
        XCTAssertEqual(decoded.airbandIdleTimeout, .thirtyMinutes)
        XCTAssertTrue(decoded.airbandShowMenuBarBadge)
        XCTAssertEqual(decoded.airbandSelectedOutputUID, "AA-BB:output")

        // Partial JSON missing new Realtime & Airband keys should cleanly fall back to defaults
        let partialData = Data(#"{"gatewayBaseURL":"http://100.64.0.1:8091"}"#.utf8)
        let partialDecoded = try JSONDecoder().decode(AppSettings.self, from: partialData)
        XCTAssertEqual(partialDecoded.gatewayBaseURL, "http://100.64.0.1:8091")
        XCTAssertEqual(partialDecoded.sttModel, "whisper-1")
        XCTAssertEqual(partialDecoded.transcriptionMode, .batchHTTP)
        XCTAssertEqual(partialDecoded.realtimeModel, "gpt-4o-transcribe")
        XCTAssertTrue(partialDecoded.realtimeFallbackToHTTP)
        XCTAssertTrue(partialDecoded.enableFnHoldToTalk)
        XCTAssertTrue(partialDecoded.autoPauseMediaWhileRecording)
        XCTAssertFalse(partialDecoded.airbandEnabled)
        XCTAssertTrue(partialDecoded.airbandAutoEnableOnConnect)
        XCTAssertTrue(partialDecoded.airbandPrewarmMic)
        XCTAssertEqual(partialDecoded.airbandIdleTimeout, .tenMinutes)

        // Legacy conversational realtimeModel values migrate automatically to pure transcription model
        let legacyRealtimeData = Data(#"{"realtimeModel":"gpt-realtime-2.1-mini"}"#.utf8)
        let migratedDecoded = try JSONDecoder().decode(AppSettings.self, from: legacyRealtimeData)
        XCTAssertEqual(migratedDecoded.realtimeModel, "gpt-4o-transcribe")
    }

    func testTranscriptEntryCodableAndHUDStates() throws {
        let entry = TranscriptEntry(
            rawText: "嗯 测试一下语音输入",
            polishedText: "测试一下语音输入。",
            finalText: "测试一下语音输入。",
            duration: 2.4,
            provider: "gemini:primary",
            sttModel: "gpt-realtime-2.1-mini",
            mode: .realtimeWS,
            wasPolished: true,
            deliveryOutcome: .copiedOnly(reason: "未授予辅助功能权限")
        )

        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(TranscriptEntry.self, from: data)
        XCTAssertEqual(decoded, entry)
        XCTAssertEqual(decoded.mode, .realtimeWS)

        // Legacy TranscriptEntry JSON without `mode` should default to `.batchHTTP`
        let legacyJSON = Data("""
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "createdAt": 0,
          "rawText": "hello",
          "finalText": "hello",
          "duration": 1.2,
          "sttModel": "whisper-1",
          "wasPolished": false,
          "deliveryOutcome": {"pasted": {}}
        }
        """.utf8)
        let legacyDecoded = try JSONDecoder().decode(TranscriptEntry.self, from: legacyJSON)
        XCTAssertEqual(legacyDecoded.mode, .batchHTTP)
        XCTAssertEqual(legacyDecoded.deliveryOutcome, .pasted)

        let now = Date()
        let startingHold = HUDState.starting(locked: false)
        let startingLocked = HUDState.starting(locked: true)
        XCTAssertEqual(startingHold, .starting(locked: false))
        XCTAssertNotEqual(startingHold, startingLocked)
        XCTAssertNotEqual(startingHold, .idle)

        let recordingDefault = HUDState.recording(locked: true, startedAt: now)
        let recordingExplicit = HUDState.recording(locked: true, startedAt: now, liveTranscript: "")
        XCTAssertEqual(recordingDefault, recordingExplicit)
        XCTAssertNotEqual(startingLocked, recordingDefault)
        XCTAssertEqual(
            HUDState.recording(locked: false, startedAt: now, liveTranscript: "你好"),
            HUDState.recording(locked: false, startedAt: now, liveTranscript: "你好")
        )
        XCTAssertNotEqual(recordingDefault, .idle)
    }

    func testRealtimeModelsAndErrorDescriptions() {
        let chunk = AudioPCMChunk(pcm16Data: Data([0x01, 0x02]))
        XCTAssertEqual(chunk.sampleRate, 24_000)
        XCTAssertEqual(chunk.pcm16Data.count, 2)

        let event = RealtimeTranscriptEvent.delta("你好")
        XCTAssertEqual(event, .delta("你好"))
        XCTAssertNotEqual(event, .connected)

        XCTAssertNotNil(VoiceInputError.realtimeConnectionFailed("timeout").errorDescription)
    }

    func testPermissionSnapshotAndErrorDescriptions() {
        let partial = PermissionSnapshot(microphone: true, accessibility: false, inputMonitoring: true)
        XCTAssertFalse(partial.allGranted)
        XCTAssertTrue(partial.canRecordAndMonitorHotkeys)
        XCTAssertTrue(partial[.microphone])
        XCTAssertFalse(partial[.accessibility])
        XCTAssertTrue(partial[.inputMonitoring])

        XCTAssertNotNil(VoiceInputError.microphonePermissionDenied.errorDescription)
        XCTAssertNotNil(VoiceInputError.payloadTooLarge(maxMB: 26).errorDescription)
    }

    func testHostBundleATSConfigurationAllowsTailscaleHTTP() {
        let ats = Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any]
        XCTAssertEqual(ats?["NSAllowsArbitraryLoads"] as? Bool, true)
        XCTAssertNil(ats?["NSAllowsLocalNetworking"])
        XCTAssertNil(ats?["NSAllowsArbitraryLoadsInWebContent"])
        XCTAssertNil(ats?["NSAllowsArbitraryLoadsForMedia"])
    }
}

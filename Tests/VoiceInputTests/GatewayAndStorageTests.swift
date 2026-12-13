import Foundation
import XCTest
@testable import VoiceInput

final class GatewayAndStorageTests: XCTestCase {
    override func tearDown() {
        MockURLProtocolStore.shared.reset()
        super.tearDown()
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    // MARK: - VoiceGatewayClient Tests

    func testVoiceGatewayTranscribeMultipartEncodingAndProviderHeader() async throws {
        let wavBytes = Data([0x52, 0x49, 0x46, 0x46, 0x01, 0x02, 0x03, 0x04])
        var settings = AppSettings.default
        settings.gatewayBaseURL = "http://127.0.0.1:8091/v1/"
        settings.sttModel = "gemini-3.8-flash"
        settings.language = .zh
        settings.customVocabulary = ["voice-gateway", "MiniMax"]
        settings.sttPromptSuffix = "使用简体中文。"

        let capture = RequestCapture()
        MockURLProtocolStore.shared.setHandler { request in
            capture.record(request: request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "application/json",
                    "x-voice-provider": "gemini:primary"
                ]
            )!
            return (response, Data(#"{"text":"  你好，voice-gateway 测试。 "}"#.utf8))
        }

        let client = VoiceGatewayClient(session: makeMockSession())
        let result = try await client.transcribe(wavData: wavBytes, settings: settings, apiKey: "sk-vg-secret")

        XCTAssertEqual(result.text, "你好，voice-gateway 测试。")
        XCTAssertEqual(result.provider, "gemini:primary")
        XCTAssertGreaterThanOrEqual(result.latencyMs, 0)

        let captured = try XCTUnwrap(capture.lastRequest)
        XCTAssertEqual(captured.url?.absoluteString, "http://127.0.0.1:8091/v1/audio/transcriptions")
        XCTAssertEqual(captured.httpMethod, "POST")
        XCTAssertEqual(captured.authorizationHeader, "Bearer sk-vg-secret")
        XCTAssertTrue(captured.contentTypeHeader?.hasPrefix("multipart/form-data; boundary=") == true)

        let bodyText = String(decoding: captured.bodyData, as: UTF8.self)
        XCTAssertTrue(bodyText.contains("name=\"file\"; filename=\"recording.wav\""))
        XCTAssertTrue(bodyText.contains("Content-Type: audio/wav"))
        XCTAssertTrue(bodyText.contains("name=\"model\"\r\n\r\ngemini-3.8-flash"))
        XCTAssertTrue(bodyText.contains("name=\"language\"\r\n\r\nzh"))
        XCTAssertTrue(bodyText.contains("name=\"prompt\"\r\n\r\n常用词汇与专有名词: voice-gateway, MiniMax\n使用简体中文。"))
    }

    func testVoiceGatewayTranscribeOmitsAutoLanguageAndEmptyOptionalFields() async throws {
        var settings = AppSettings.default
        settings.gatewayBaseURL = "https://gw.example.com/voice/"
        settings.sttModel = "whisper-1"
        settings.language = .auto
        settings.customVocabulary = []
        settings.sttPromptSuffix = ""

        let capture = RequestCapture()
        MockURLProtocolStore.shared.setHandler { request in
            capture.record(request: request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"text":"Hello world"}"#.utf8))
        }

        let client = VoiceGatewayClient(session: makeMockSession())
        let result = try await client.transcribe(wavData: Data([0xAA, 0xBB]), settings: settings, apiKey: nil)

        XCTAssertEqual(result.text, "Hello world")
        XCTAssertNil(result.provider)

        let captured = try XCTUnwrap(capture.lastRequest)
        XCTAssertEqual(captured.url?.absoluteString, "https://gw.example.com/voice/v1/audio/transcriptions")
        XCTAssertNil(captured.authorizationHeader)

        let bodyText = String(decoding: captured.bodyData, as: UTF8.self)
        XCTAssertFalse(bodyText.contains("name=\"language\""))
        XCTAssertFalse(bodyText.contains("name=\"prompt\""))
    }

    func testVoiceGatewayErrorMappings() async {
        let client = VoiceGatewayClient(session: makeMockSession())
        let wav = Data([0x01, 0x02])
        let settings = AppSettings.default

        let cases: [(Int, Data, VoiceInputError)] = [
            (
                401,
                Data(#"{"error":{"message":"invalid token","type":"invalid_request_error"}}"#.utf8),
                .unauthorized("invalid token")
            ),
            (
                413,
                Data(),
                .payloadTooLarge(maxMB: 26)
            ),
            (
                429,
                Data(#"{"error":{"message":"quota exhausted"}}"#.utf8),
                .gatewayRateLimited("quota exhausted")
            ),
            (
                502,
                Data(#"{"error":{"message":"upstream timeout"}}"#.utf8),
                .gatewayServerError(statusCode: 502, message: "upstream timeout")
            ),
            (
                200,
                Data(#"{"text":"   "}"#.utf8),
                .emptyTranscript
            )
        ]

        for (statusCode, body, expectedError) in cases {
            MockURLProtocolStore.shared.setHandler { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
                return (response, body)
            }

            do {
                _ = try await client.transcribe(wavData: wav, settings: settings, apiKey: "k")
                XCTFail("Expected error \(expectedError) for status \(statusCode)")
            } catch let error as VoiceInputError {
                XCTAssertEqual(error, expectedError)
            } catch {
                XCTFail("Unexpected error type: \(error)")
            }
        }
    }

    func testVoiceGatewayTestConnectionWithAndWithoutAPIKey() async {
        let client = VoiceGatewayClient(session: makeMockSession())

        // 1. Healthy without API key -> only /healthz probed
        MockURLProtocolStore.shared.setHandler { request in
            XCTAssertEqual(request.url?.path, "/healthz")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("ok".utf8))
        }
        let openResult = await client.testConnection(baseURL: "http://127.0.0.1:8091/", apiKey: nil)
        XCTAssertTrue(openResult.reachable)
        XCTAssertEqual(openResult.statusCode, 200)

        // 2. /healthz 200 + /v1/models 401 -> surfaces 401 clearly
        MockURLProtocolStore.shared.setHandler { request in
            if request.url?.path == "/healthz" {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data("ok".utf8))
            }
            XCTAssertEqual(request.url?.path, "/v1/models")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer bad-key")
            let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":{"message":"Unauthorized"}}"#.utf8))
        }
        let unauthorizedResult = await client.testConnection(baseURL: "http://127.0.0.1:8091", apiKey: "bad-key")
        XCTAssertFalse(unauthorizedResult.reachable)
        XCTAssertEqual(unauthorizedResult.statusCode, 401)
        XCTAssertTrue(unauthorizedResult.detail.contains("401"))

        // 3. /healthz 200 + /v1/models 200 -> reachable true
        MockURLProtocolStore.shared.setHandler { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"data":[]}"#.utf8))
        }
        let validResult = await client.testConnection(baseURL: "http://127.0.0.1:8091/v1", apiKey: "good-key")
        XCTAssertTrue(validResult.reachable)
        XCTAssertEqual(validResult.statusCode, 200)
    }

    // MARK: - RealtimeTranscriptionClient Tests

    func testRealtimeWebSocketURLBuilder() throws {
        XCTAssertEqual(
            try RealtimeTranscriptionClient.buildWebSocketURL(baseURL: "http://127.0.0.1:8091").absoluteString,
            "ws://127.0.0.1:8091/v1/realtime?intent=transcription"
        )
        XCTAssertEqual(
            try RealtimeTranscriptionClient.buildWebSocketURL(baseURL: "https://api.openai.com/", model: "gpt-4o-transcribe").absoluteString,
            "wss://api.openai.com/v1/realtime?intent=transcription"
        )
        XCTAssertEqual(
            try RealtimeTranscriptionClient.buildWebSocketURL(baseURL: "https://proxy.example.com/openai/v1/", model: "gpt-4o-mini-transcribe").absoluteString,
            "wss://proxy.example.com/openai/v1/realtime?intent=transcription"
        )
        XCTAssertEqual(
            try RealtimeTranscriptionClient.buildWebSocketURL(baseURL: "http://127.0.0.1:8091/v1").absoluteString,
            "ws://127.0.0.1:8091/v1/realtime?intent=transcription"
        )

        XCTAssertThrowsError(
            try RealtimeTranscriptionClient.buildWebSocketURL(baseURL: "ftp://invalid.example.com", model: "m")
        ) { error in
            XCTAssertEqual(error as? VoiceInputError, .invalidGatewayURL("ftp://invalid.example.com"))
        }
    }

    func testRealtimeEventAccumulatorGAAndBetaAndMultiSegment() throws {
        var accumulator = RealtimeTranscriptAccumulator()

        // transcription_session.created / session.updated -> .connected
        let createdActions = accumulator.processEventData(Data(#"{"type":"transcription_session.created"}"#.utf8))
        XCTAssertEqual(createdActions, [.emit(.connected)])

        // Track uncommitted bytes & pending committed items (item_1, item_2)
        accumulator.recordAppendedAudio(byteCount: 4_800)
        XCTAssertEqual(accumulator.uncommittedBytes, 4_800)
        _ = accumulator.processEventData(Data(#"{"type":"input_audio_buffer.committed","item_id":"item_1"}"#.utf8))
        XCTAssertEqual(accumulator.uncommittedBytes, 0)
        XCTAssertEqual(accumulator.pendingItemIDs, ["item_1"])

        _ = accumulator.processEventData(Data(#"{"type":"input_audio_buffer.committed","item_id":"item_2"}"#.utf8))
        XCTAssertEqual(accumulator.pendingItemIDs, ["item_1", "item_2"])

        // Deltas arrive and out-of-order completion still preserves item_1 before item_2
        let d1 = accumulator.processEventData(Data(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_1","delta":"Hello"}"#.utf8))
        XCTAssertEqual(d1, [.emit(.delta("Hello")), .emit(.partialReplace("Hello"))])
        let d2 = accumulator.processEventData(Data(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_2","delta":"world"}"#.utf8))
        XCTAssertEqual(d2, [.emit(.delta("world")), .emit(.partialReplace("Hello world"))])

        // Begin finalizing while item_1 and item_2 are still pending and tail audio < 4800
        accumulator.recordAppendedAudio(byteCount: 1_200)
        let smallPlan = accumulator.beginFinalizing()
        XCTAssertFalse(smallPlan.shouldCommit)
        XCTAssertTrue(smallPlan.shouldWaitForTranscription)

        // item_2 completes first -> stays in order after item_1, does not resolve yet because item_1 is still pending
        let done2 = accumulator.processEventData(Data(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_2","transcript":"world."}"#.utf8))
        XCTAssertEqual(done2, [.emit(.partialReplace("Hello world."))])

        // item_1 completes -> resolves finalize now that all pending items finished
        let done1 = accumulator.processEventData(Data(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"Hello,"}"#.utf8))
        XCTAssertEqual(done1, [.emit(.partialReplace("Hello, world.")), .resolveFinalize])

        // Benign commit_empty when nothing is pending also resolves cleanly
        let benignActions = accumulator.processEventData(
            Data(#"{"type":"error","error":{"code":"input_audio_buffer_commit_empty","message":"buffer too small"}}"#.utf8)
        )
        XCTAssertEqual(benignActions, [.resolveFinalize])
    }

    func testRealtimeAccumulatorLegacyFallbackAndFatalError() {
        var accumulator = RealtimeTranscriptAccumulator()

        // GA schema rejection triggers legacy transcription_session.update fallback
        let fallbackActions = accumulator.processEventData(
            Data(#"{"type":"error","error":{"type":"invalid_request_error","code":"unknown_parameter","param":"session.type","message":"Unknown parameter: 'session.type'."}}"#.utf8)
        )
        XCTAssertEqual(fallbackActions, [.retryWithLegacySchema])
        XCTAssertTrue(accumulator.useLegacySchema)

        // Commit item then append trailing 9600 bytes, then fail its transcription during finalize
        _ = accumulator.processEventData(Data(#"{"type":"input_audio_buffer.committed","item_id":"item_fail"}"#.utf8))
        accumulator.recordAppendedAudio(byteCount: 9_600)
        let plan = accumulator.beginFinalizing()
        XCTAssertTrue(plan.shouldCommit)
        XCTAssertTrue(plan.shouldWaitForTranscription)
        XCTAssertTrue(plan.useLegacySchema)

        _ = accumulator.processEventData(Data(#"{"type":"input_audio_buffer.committed","item_id":"item_tail"}"#.utf8))
        let partialFail = accumulator.processEventData(
            Data(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item_fail","error":{"message":"audio corrupt"}}"#.utf8)
        )
        XCTAssertEqual(partialFail, [])

        let finalFail = accumulator.processEventData(
            Data(#"{"type":"error","error":{"code":"server_error","message":"upstream dropped"}}"#.utf8)
        )
        XCTAssertEqual(finalFail, [.emit(.error("upstream dropped")), .failFinalize("upstream dropped")])
    }

    func testRealtimeSessionUpdateJSONPayloads() throws {
        var settings = AppSettings.default
        settings.language = .zh
        settings.customVocabulary = ["voice-gateway"]
        settings.realtimeModel = "gpt-realtime-2.1-mini"

        let gaJSON = try RealtimeTranscriptionSession.buildSessionUpdateJSON(settings: settings, legacySchema: false)
        let gaObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(gaJSON.utf8)) as? [String: Any])
        XCTAssertEqual(gaObj["type"] as? String, "session.update")
        let gaSession = try XCTUnwrap(gaObj["session"] as? [String: Any])
        XCTAssertEqual(gaSession["type"] as? String, "transcription")
        XCTAssertNil(gaSession["output_modalities"])
        XCTAssertNil(gaSession["instructions"])

        let gaAudio = try XCTUnwrap(gaSession["audio"] as? [String: Any])
        let gaInput = try XCTUnwrap(gaAudio["input"] as? [String: Any])
        let gaTranscription = try XCTUnwrap(gaInput["transcription"] as? [String: Any])
        XCTAssertEqual(gaTranscription["model"] as? String, "gpt-4o-transcribe")
        XCTAssertEqual(gaTranscription["language"] as? String, "zh")
        let gaPrompt = try XCTUnwrap(gaTranscription["prompt"] as? String)
        XCTAssertTrue(gaPrompt.contains("voice-gateway"))
        let gaTurn = try XCTUnwrap(gaInput["turn_detection"] as? [String: Any])
        XCTAssertNil(gaTurn["create_response"])

        let legacyJSON = try RealtimeTranscriptionSession.buildSessionUpdateJSON(settings: settings, legacySchema: true)
        let legacyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(legacyJSON.utf8)) as? [String: Any])
        XCTAssertEqual(legacyObj["type"] as? String, "transcription_session.update")
        let legacySession = try XCTUnwrap(legacyObj["session"] as? [String: Any])
        XCTAssertEqual(legacySession["input_audio_format"] as? String, "pcm16")
        let legacyTranscription = try XCTUnwrap(legacySession["input_audio_transcription"] as? [String: Any])
        XCTAssertEqual(legacyTranscription["model"] as? String, "gpt-4o-transcribe")
        XCTAssertEqual(legacyTranscription["language"] as? String, "zh")
    }

    // MARK: - LLMRewriteClient Tests

    func testLLMRewriteEndpointNormalization() throws {
        XCTAssertEqual(
            try LLMRewriteClient.chatCompletionsURL(from: "https://api.openai.com").absoluteString,
            "https://api.openai.com/v1/chat/completions"
        )
        XCTAssertEqual(
            try LLMRewriteClient.chatCompletionsURL(from: "https://api.openai.com/v1/").absoluteString,
            "https://api.openai.com/v1/chat/completions"
        )
        XCTAssertEqual(
            try LLMRewriteClient.chatCompletionsURL(from: "https://api.openai.com/v1/chat/completions/").absoluteString,
            "https://api.openai.com/v1/chat/completions"
        )
        XCTAssertEqual(
            try LLMRewriteClient.chatCompletionsURL(from: "https://openrouter.ai/api/v1").absoluteString,
            "https://openrouter.ai/api/v1/chat/completions"
        )
    }

    func testLLMRewritePayloadTrimmingAndErrors() async throws {
        var settings = AppSettings.default
        settings.llmBaseURL = "https://llm.example.com"
        settings.llmModel = "gpt-4o-mini"
        settings.customVocabulary = ["VoiceInput", "XcodeGen"]

        let capture = RequestCapture()
        MockURLProtocolStore.shared.setHandler { request in
            capture.record(request: request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"choices":[{"message":{"content":"  今天测试一下 VoiceInput 语音系统。 \n"}}]}"#.utf8))
        }

        let client = LLMRewriteClient(session: makeMockSession())
        let rewritten = try await client.testConnection(settings: settings, apiKey: "sk-llm-123")
        XCTAssertEqual(rewritten, "今天测试一下 VoiceInput 语音系统。")

        let captured = try XCTUnwrap(capture.lastRequest)
        XCTAssertEqual(captured.url?.absoluteString, "https://llm.example.com/v1/chat/completions")
        XCTAssertEqual(captured.authorizationHeader, "Bearer sk-llm-123")

        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: captured.bodyData) as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, "gpt-4o-mini")
        XCTAssertEqual(payload["temperature"] as? Double, 0.1)
        let messages = try XCTUnwrap(payload["messages"] as? [[String: String]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"], "system")
        XCTAssertTrue(messages[0]["content"]?.contains("VoiceInput, XcodeGen") == true)
        XCTAssertEqual(messages[1]["role"], "user")
        XCTAssertEqual(messages[1]["content"], "嗯那个今天测试一下语音输入系统")

        // Server error -> VoiceInputError.llmRewriteFailed
        MockURLProtocolStore.shared.setHandler { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":{"message":"rate limit"}}"#.utf8))
        }
        do {
            _ = try await client.rewrite(text: "测试", settings: settings, apiKey: "k")
            XCTFail("Expected llmRewriteFailed")
        } catch let error as VoiceInputError {
            XCTAssertEqual(error, .llmRewriteFailed("HTTP 500：rate limit"))
        }
    }

    // MARK: - Storage Tests

    func testSettingsStorePersistence() {
        let suiteName = "com.shawn.voiceinput.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(userDefaults: defaults)
        XCTAssertEqual(store.load(), .default)

        var updated = AppSettings.default
        updated.gatewayBaseURL = "http://100.64.0.1:8091"
        updated.transcriptionMode = .realtimeWS
        updated.customVocabulary = ["voice-gateway"]
        updated.enableLLMRewrite = true
        store.save(updated)

        let reloadedStore = SettingsStore(userDefaults: defaults)
        XCTAssertEqual(reloadedStore.load(), updated)
    }

    func testHistoryStoreOrderingDeleteClearAndCap() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceinput-history-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("nested/history.json")
        let store = HistoryStore(fileURL: fileURL, maxEntries: 3)

        let t0 = Date(timeIntervalSince1970: 1_000)
        let e1 = TranscriptEntry(createdAt: t0, rawText: "one", finalText: "one", duration: 1.0, sttModel: "whisper-1", deliveryOutcome: .pasted)
        let e2 = TranscriptEntry(createdAt: t0.addingTimeInterval(10), rawText: "two", finalText: "two", duration: 1.0, sttModel: "whisper-1", deliveryOutcome: .pasted)
        let e3 = TranscriptEntry(createdAt: t0.addingTimeInterval(20), rawText: "three", finalText: "three", duration: 1.0, sttModel: "whisper-1", deliveryOutcome: .pasted)
        let e4 = TranscriptEntry(createdAt: t0.addingTimeInterval(30), rawText: "four", finalText: "four", duration: 1.0, sttModel: "whisper-1", deliveryOutcome: .copiedOnly(reason: "test"))

        try await store.append(e1)
        try await store.append(e3)
        try await store.append(e2)
        try await store.append(e4)

        // Newest-first and capped at 3 (oldest e1 evicted)
        let loaded = try await store.loadEntries()
        XCTAssertEqual(loaded.map(\.finalText), ["four", "three", "two"])

        // Reload from disk in fresh actor instance
        let freshStore = HistoryStore(fileURL: fileURL, maxEntries: 3)
        let fromDisk = try await freshStore.loadEntries()
        XCTAssertEqual(fromDisk.map(\.id), [e4.id, e3.id, e2.id])

        // Delete single item
        try await freshStore.delete(id: e3.id)
        let afterDelete = try await freshStore.loadEntries()
        XCTAssertEqual(afterDelete.map(\.id), [e4.id, e2.id])

        // Clear all
        try await freshStore.clearAll()
        let afterClear = try await freshStore.loadEntries()
        XCTAssertTrue(afterClear.isEmpty)
    }

    // MARK: - GitHub Update Service Tests

    func testSemanticVersionParsingAndComparison() {
        let v1 = AppSemanticVersion(parsing: "macos-v0.1.2")
        let v2 = AppSemanticVersion(parsing: "v0.10.0")
        let v3 = AppSemanticVersion(parsing: "0.2.9-beta.1")
        let v4 = AppSemanticVersion(parsing: "1.4")

        XCTAssertEqual(v1, AppSemanticVersion(major: 0, minor: 1, patch: 2))
        XCTAssertEqual(v1?.displayString, "0.1.2")
        XCTAssertEqual(v4, AppSemanticVersion(major: 1, minor: 4, patch: 0))
        XCTAssertTrue(v2! > v3!)
        XCTAssertTrue(v3! > v1!)
        XCTAssertNil(AppSemanticVersion(parsing: "invalid-tag"))
    }

    func testGitHubUpdateSelectsNewestDMGAndExtractsSHA256() {
        let current = AppSemanticVersion(major: 0, minor: 1, patch: 1)
        let bodySHA = String(repeating: "a", count: 64)
        let digestHex = String(repeating: "f", count: 64)

        let releases: [GitHubReleaseDTO] = [
            GitHubReleaseDTO(
                tagName: "macos-v0.9.0",
                name: "Draft Future",
                body: nil,
                htmlURL: "https://github.com/hqwuzhaoyi/voice-gateway/releases/tag/macos-v0.9.0",
                draft: true,
                prerelease: false,
                publishedAt: nil,
                assets: [
                    GitHubReleaseAssetDTO(
                        name: "VoiceInput-0.9.0-arm64.dmg",
                        size: 1_234_567,
                        browserDownloadURL: "https://example.com/0.9.0.dmg",
                        digest: "sha256:\(digestHex)"
                    )
                ]
            ),
            GitHubReleaseDTO(
                tagName: "v2.0.0",
                name: "Gateway Server Only",
                body: "No macOS DMG asset",
                htmlURL: "https://github.com/hqwuzhaoyi/voice-gateway/releases/tag/v2.0.0",
                draft: false,
                prerelease: false,
                publishedAt: nil,
                assets: [
                    GitHubReleaseAssetDTO(
                        name: "voice-gateway-linux.tar.gz",
                        size: 500_000,
                        browserDownloadURL: "https://example.com/gateway.tar.gz",
                        digest: nil
                    )
                ]
            ),
            GitHubReleaseDTO(
                tagName: "macos-v0.1.2",
                name: "VoiceInput macOS v0.1.2",
                body: "SHA-256: \(bodySHA)",
                htmlURL: "https://github.com/hqwuzhaoyi/voice-gateway/releases/tag/macos-v0.1.2",
                draft: false,
                prerelease: false,
                publishedAt: "2026-12-04T09:15:00Z",
                assets: [
                    GitHubReleaseAssetDTO(
                        name: "VoiceInput-0.1.2-arm64.dmg",
                        size: 1_350_000,
                        browserDownloadURL: "https://example.com/VoiceInput-0.1.2-arm64.dmg",
                        digest: "sha256:\(digestHex)"
                    )
                ]
            )
        ]

        let selected = GitHubUpdateService.selectLatestUpdate(from: releases, currentVersion: current)
        XCTAssertNotNil(selected)
        XCTAssertEqual(selected?.tagName, "macos-v0.1.2")
        XCTAssertEqual(selected?.version, AppSemanticVersion(major: 0, minor: 1, patch: 2))
        XCTAssertEqual(selected?.assetName, "VoiceInput-0.1.2-arm64.dmg")
        XCTAssertEqual(selected?.expectedSHA256, digestHex)

        // When already at 0.1.2, returns nil
        XCTAssertNil(
            GitHubUpdateService.selectLatestUpdate(
                from: releases,
                currentVersion: AppSemanticVersion(major: 0, minor: 1, patch: 2)
            )
        )
        // Body fallback SHA extraction works when asset digest is absent
        XCTAssertEqual(
            GitHubUpdateService.extractSHA256(assetDigest: nil, releaseBody: "Checksum: `\(bodySHA)`"),
            bodySHA
        )
    }

    func testGitHubUpdateServiceCheckLatestReleaseOverMockHTTP() async throws {
        let capture = RequestCapture()
        let digestHex = String(repeating: "c", count: 64)
        let json = """
        [
          {
            "tag_name": "macos-v0.1.2",
            "name": "VoiceInput macOS v0.1.2",
            "body": "新增应用内自动更新",
            "html_url": "https://github.com/hqwuzhaoyi/voice-gateway/releases/tag/macos-v0.1.2",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-12-04T09:20:00Z",
            "assets": [
              {
                "name": "VoiceInput-0.1.2-arm64.dmg",
                "size": 1400000,
                "browser_download_url": "https://github.com/hqwuzhaoyi/voice-gateway/releases/download/macos-v0.1.2/VoiceInput-0.1.2-arm64.dmg",
                "digest": "sha256:\(digestHex)"
              }
            ]
          }
        ]
        """

        MockURLProtocolStore.shared.setHandler { request in
            capture.record(request: request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(json.utf8))
        }

        let service = GitHubUpdateService(
            owner: "hqwuzhaoyi",
            repo: "voice-gateway",
            currentVersion: "0.1.1",
            session: makeMockSession()
        )
        let latest = try await service.checkLatestRelease()

        XCTAssertEqual(capture.lastRequest?.url?.absoluteString, "https://api.github.com/repos/hqwuzhaoyi/voice-gateway/releases?per_page=20")
        XCTAssertEqual(latest?.version, AppSemanticVersion(major: 0, minor: 1, patch: 2))
        XCTAssertEqual(latest?.expectedSHA256, digestHex)
    }
}

// MARK: - URLProtocol Mock Helpers

private struct CapturedRequest: Sendable {
    let url: URL?
    let httpMethod: String?
    let authorizationHeader: String?
    let contentTypeHeader: String?
    let bodyData: Data
}

private final class RequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: CapturedRequest?

    var lastRequest: CapturedRequest? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func record(request: URLRequest) {
        let body = Self.readBody(from: request)
        let item = CapturedRequest(
            url: request.url,
            httpMethod: request.httpMethod,
            authorizationHeader: request.value(forHTTPHeaderField: "Authorization"),
            contentTypeHeader: request.value(forHTTPHeaderField: "Content-Type"),
            bodyData: body
        )
        lock.lock()
        storage = item
        lock.unlock()
    }

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 4_096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let readCount = stream.read(&buffer, maxLength: bufferSize)
            if readCount > 0 {
                data.append(buffer, count: readCount)
            } else {
                break
            }
        }
        return data
    }
}

private final class MockURLProtocolStore: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    static let shared = MockURLProtocolStore()

    private let lock = NSLock()
    private var handler: Handler?

    func setHandler(_ handler: @escaping Handler) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    func currentHandler() -> Handler? {
        lock.lock()
        defer { lock.unlock() }
        return handler
    }
}

private final class MockURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = MockURLProtocolStore.shared.currentHandler() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

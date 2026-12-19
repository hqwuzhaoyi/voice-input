import Foundation

// MARK: - Speech & Trigger Configuration Types

/// Transport mode used for speech-to-text transcription.
enum TranscriptionMode: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case batchHTTP
    case realtimeWS

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .batchHTTP: return "标准模式 (HTTP)"
        case .realtimeWS: return "实时模式 (Realtime)"
        }
    }
}

/// Preferred spoken language passed to `voice-gateway` STT (`language` multipart field).
enum SpeechLanguage: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case auto
    case zh
    case en
    case ja

    var id: String { rawValue }

    /// Language code forwarded to `/v1/audio/transcriptions`, or `nil` for auto-detection.
    var sttParameter: String? {
        switch self {
        case .auto: return nil
        case .zh, .en, .ja: return rawValue
        }
    }

    var displayName: String {
        switch self {
        case .auto: return "自动识别"
        case .zh: return "中文"
        case .en: return "English"
        case .ja: return "日本語"
        }
    }
}

/// Optional fallback shortcut for external keyboards or users who disable Fn/Globe capture.
enum FallbackShortcut: Codable, Equatable, Hashable, Sendable {
    case none
    case rightOption
    case rightCommand
    case keyCombo(keyCode: UInt16, modifiers: UInt64, displayLabel: String)

    var displayLabel: String {
        switch self {
        case .none:
            return "未设置"
        case .rightOption:
            return "右 Option (⌥)"
        case .rightCommand:
            return "右 Command (⌘)"
        case .keyCombo(_, _, let label):
            return label
        }
    }
}

/// How the fallback shortcut triggers recording.
enum FallbackTriggerMode: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case holdToTalk
    case toggle

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .holdToTalk: return "按住说话"
        case .toggle: return "按一下开关"
        }
    }
}

/// Screen anchor for the floating recording HUD capsule.
enum HUDPosition: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case bottomCenter
    case topCenter

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bottomCenter: return "屏幕底部居中"
        case .topCenter: return "屏幕顶部居中"
        }
    }
}

/// Preset idle timeouts for releasing AirPods Stereo HFP back to A2DP.
enum AirbandIdleTimeout: Int, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case never = 0
    case fiveMinutes = 5
    case tenMinutes = 10
    case thirtyMinutes = 30

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .never: return "永不"
        case .fiveMinutes: return "5 分钟"
        case .tenMinutes: return "10 分钟"
        case .thirtyMinutes: return "30 分钟"
        }
    }
}

/// Preset system prompts for optional external OpenAI-compatible LLM text cleanup.
enum LLMRewritePreset: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case lightClean
    case conciseWritten
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lightClean: return "轻度润色（去口癖与标点）"
        case .conciseWritten: return "精简书面语"
        case .custom: return "自定义提示词"
        }
    }

    var defaultSystemPrompt: String {
        switch self {
        case .lightClean:
            return """
            你是一个语音听写文本整理助手。请保留说话者的原意、语种和中英文混排风格，仅去除无意义的口头禅、重复卡顿词并补充自然标点，不要扩写或回答问题。只输出整理后的最终文本。
            """
        case .conciseWritten:
            return """
            你是一个语音听写文本整理助手。请在保持核心意思与关键术语不变的前提下，将口语转写润色为清晰、简洁、自然的书面表达，修正语病与标点。只输出整理后的最终文本。
            """
        case .custom:
            return ""
        }
    }
}

// MARK: - AppSettings

/// Persistent non-secret user preferences for `VoiceInput`.
/// API keys are never stored here; use `KeychainStoring` with `SecretKeyKind`.
struct AppSettings: Codable, Equatable, Sendable {
    // Gateway
    var gatewayBaseURL: String
    var sttModel: String
    var transcriptionMode: TranscriptionMode
    var realtimeModel: String
    var realtimeFallbackToHTTP: Bool
    var language: SpeechLanguage
    var customVocabulary: [String]
    var sttPromptSuffix: String

    // Hotkeys
    var enableFnHoldToTalk: Bool
    var enableFnDoubleTapLock: Bool
    var fallbackShortcut: FallbackShortcut
    var fallbackMode: FallbackTriggerMode

    // Audio & Paste
    var selectedInputDeviceUID: String?
    var autoPauseMediaWhileRecording: Bool
    var restoreClipboardAfterPaste: Bool
    var playSoundEffects: Bool
    var hudPosition: HUDPosition
    var launchAtLogin: Bool
    var autoCheckForUpdates: Bool
    var autoReturnAfterInsert: Bool

    // LLM Rewrite
    var enableLLMRewrite: Bool
    var llmBaseURL: String
    var llmModel: String
    var llmPreset: LLMRewritePreset
    var llmCustomPrompt: String

    // Airband (AirPods 48 kHz Stereo HFP + Instant Mic)
    var airbandEnabled: Bool
    var airbandPrewarmMic: Bool
    var airbandAutoEnableOnConnect: Bool
    var airbandPauseOnSleep: Bool
    var airbandPauseOnScreenLock: Bool
    var airbandIdleTimeout: AirbandIdleTimeout
    var airbandDeferReleaseWhilePlaying: Bool
    var airbandShowMenuBarBadge: Bool
    var airbandSelectedOutputUID: String?

    // Diagnostics (experiment switches, off by default; write nothing when off)
    var pipelineTimingExport: Bool
    var realtimeFrameDump: Bool

    static let `default` = AppSettings()

    init(
        gatewayBaseURL: String = "http://127.0.0.1:8091",
        sttModel: String = "whisper-1",
        transcriptionMode: TranscriptionMode = .batchHTTP,
        realtimeModel: String = "gpt-4o-transcribe",
        realtimeFallbackToHTTP: Bool = true,
        language: SpeechLanguage = .auto,
        customVocabulary: [String] = [],
        sttPromptSuffix: String = "",
        enableFnHoldToTalk: Bool = true,
        enableFnDoubleTapLock: Bool = true,
        fallbackShortcut: FallbackShortcut = .none,
        fallbackMode: FallbackTriggerMode = .holdToTalk,
        selectedInputDeviceUID: String? = nil,
        autoPauseMediaWhileRecording: Bool = true,
        restoreClipboardAfterPaste: Bool = true,
        playSoundEffects: Bool = true,
        hudPosition: HUDPosition = .bottomCenter,
        launchAtLogin: Bool = false,
        autoCheckForUpdates: Bool = true,
        autoReturnAfterInsert: Bool = true,
        enableLLMRewrite: Bool = false,
        llmBaseURL: String = "https://api.openai.com/v1",
        llmModel: String = "gpt-4o-mini",
        llmPreset: LLMRewritePreset = .lightClean,
        llmCustomPrompt: String = "",
        airbandEnabled: Bool = false,
        airbandPrewarmMic: Bool = true,
        airbandAutoEnableOnConnect: Bool = true,
        airbandPauseOnSleep: Bool = true,
        airbandPauseOnScreenLock: Bool = false,
        airbandIdleTimeout: AirbandIdleTimeout = .tenMinutes,
        airbandDeferReleaseWhilePlaying: Bool = true,
        airbandShowMenuBarBadge: Bool = false,
        airbandSelectedOutputUID: String? = nil,
        pipelineTimingExport: Bool = false,
        realtimeFrameDump: Bool = false
    ) {
        self.gatewayBaseURL = gatewayBaseURL
        self.sttModel = sttModel
        self.transcriptionMode = transcriptionMode
        self.realtimeModel = realtimeModel
        self.realtimeFallbackToHTTP = realtimeFallbackToHTTP
        self.language = language
        self.customVocabulary = customVocabulary
        self.sttPromptSuffix = sttPromptSuffix
        self.enableFnHoldToTalk = enableFnHoldToTalk
        self.enableFnDoubleTapLock = enableFnDoubleTapLock
        self.fallbackShortcut = fallbackShortcut
        self.fallbackMode = fallbackMode
        self.selectedInputDeviceUID = selectedInputDeviceUID
        self.autoPauseMediaWhileRecording = autoPauseMediaWhileRecording
        self.restoreClipboardAfterPaste = restoreClipboardAfterPaste
        self.playSoundEffects = playSoundEffects
        self.hudPosition = hudPosition
        self.launchAtLogin = launchAtLogin
        self.autoCheckForUpdates = autoCheckForUpdates
        self.autoReturnAfterInsert = autoReturnAfterInsert
        self.enableLLMRewrite = enableLLMRewrite
        self.llmBaseURL = llmBaseURL
        self.llmModel = llmModel
        self.llmPreset = llmPreset
        self.llmCustomPrompt = llmCustomPrompt
        self.airbandEnabled = airbandEnabled
        self.airbandPrewarmMic = airbandPrewarmMic
        self.airbandAutoEnableOnConnect = airbandAutoEnableOnConnect
        self.airbandPauseOnSleep = airbandPauseOnSleep
        self.airbandPauseOnScreenLock = airbandPauseOnScreenLock
        self.airbandIdleTimeout = airbandIdleTimeout
        self.airbandDeferReleaseWhilePlaying = airbandDeferReleaseWhilePlaying
        self.airbandShowMenuBarBadge = airbandShowMenuBarBadge
        self.airbandSelectedOutputUID = airbandSelectedOutputUID
        self.pipelineTimingExport = pipelineTimingExport
        self.realtimeFrameDump = realtimeFrameDump
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings.default

        self.gatewayBaseURL = try container.decodeIfPresent(String.self, forKey: .gatewayBaseURL) ?? defaults.gatewayBaseURL
        self.sttModel = try container.decodeIfPresent(String.self, forKey: .sttModel) ?? defaults.sttModel
        self.transcriptionMode = try container.decodeIfPresent(TranscriptionMode.self, forKey: .transcriptionMode) ?? defaults.transcriptionMode
        let decodedRealtimeModel = try container.decodeIfPresent(String.self, forKey: .realtimeModel) ?? defaults.realtimeModel
        let cleanedRealtimeModel = decodedRealtimeModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanedRealtimeModel.isEmpty || cleanedRealtimeModel.lowercased().hasPrefix("gpt-realtime") {
            self.realtimeModel = defaults.realtimeModel
        } else {
            self.realtimeModel = cleanedRealtimeModel
        }
        self.realtimeFallbackToHTTP = try container.decodeIfPresent(Bool.self, forKey: .realtimeFallbackToHTTP) ?? defaults.realtimeFallbackToHTTP
        self.language = try container.decodeIfPresent(SpeechLanguage.self, forKey: .language) ?? defaults.language
        self.customVocabulary = try container.decodeIfPresent([String].self, forKey: .customVocabulary) ?? defaults.customVocabulary
        self.sttPromptSuffix = try container.decodeIfPresent(String.self, forKey: .sttPromptSuffix) ?? defaults.sttPromptSuffix

        self.enableFnHoldToTalk = try container.decodeIfPresent(Bool.self, forKey: .enableFnHoldToTalk) ?? defaults.enableFnHoldToTalk
        self.enableFnDoubleTapLock = try container.decodeIfPresent(Bool.self, forKey: .enableFnDoubleTapLock) ?? defaults.enableFnDoubleTapLock
        self.fallbackShortcut = try container.decodeIfPresent(FallbackShortcut.self, forKey: .fallbackShortcut) ?? defaults.fallbackShortcut
        self.fallbackMode = try container.decodeIfPresent(FallbackTriggerMode.self, forKey: .fallbackMode) ?? defaults.fallbackMode

        self.selectedInputDeviceUID = try container.decodeIfPresent(String.self, forKey: .selectedInputDeviceUID)
        self.autoPauseMediaWhileRecording = try container.decodeIfPresent(Bool.self, forKey: .autoPauseMediaWhileRecording) ?? defaults.autoPauseMediaWhileRecording
        self.restoreClipboardAfterPaste = try container.decodeIfPresent(Bool.self, forKey: .restoreClipboardAfterPaste) ?? defaults.restoreClipboardAfterPaste
        self.playSoundEffects = try container.decodeIfPresent(Bool.self, forKey: .playSoundEffects) ?? defaults.playSoundEffects
        self.hudPosition = try container.decodeIfPresent(HUDPosition.self, forKey: .hudPosition) ?? defaults.hudPosition
        self.launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        self.autoCheckForUpdates = try container.decodeIfPresent(Bool.self, forKey: .autoCheckForUpdates) ?? defaults.autoCheckForUpdates
        self.autoReturnAfterInsert = try container.decodeIfPresent(Bool.self, forKey: .autoReturnAfterInsert) ?? defaults.autoReturnAfterInsert

        self.enableLLMRewrite = try container.decodeIfPresent(Bool.self, forKey: .enableLLMRewrite) ?? defaults.enableLLMRewrite
        self.llmBaseURL = try container.decodeIfPresent(String.self, forKey: .llmBaseURL) ?? defaults.llmBaseURL
        self.llmModel = try container.decodeIfPresent(String.self, forKey: .llmModel) ?? defaults.llmModel
        self.llmPreset = try container.decodeIfPresent(LLMRewritePreset.self, forKey: .llmPreset) ?? defaults.llmPreset
        self.llmCustomPrompt = try container.decodeIfPresent(String.self, forKey: .llmCustomPrompt) ?? defaults.llmCustomPrompt

        self.airbandEnabled = try container.decodeIfPresent(Bool.self, forKey: .airbandEnabled) ?? defaults.airbandEnabled
        self.airbandPrewarmMic = try container.decodeIfPresent(Bool.self, forKey: .airbandPrewarmMic) ?? defaults.airbandPrewarmMic
        self.airbandAutoEnableOnConnect = try container.decodeIfPresent(Bool.self, forKey: .airbandAutoEnableOnConnect) ?? defaults.airbandAutoEnableOnConnect
        self.airbandPauseOnSleep = try container.decodeIfPresent(Bool.self, forKey: .airbandPauseOnSleep) ?? defaults.airbandPauseOnSleep
        self.airbandPauseOnScreenLock = try container.decodeIfPresent(Bool.self, forKey: .airbandPauseOnScreenLock) ?? defaults.airbandPauseOnScreenLock
        self.airbandIdleTimeout = try container.decodeIfPresent(AirbandIdleTimeout.self, forKey: .airbandIdleTimeout) ?? defaults.airbandIdleTimeout
        self.airbandDeferReleaseWhilePlaying = try container.decodeIfPresent(Bool.self, forKey: .airbandDeferReleaseWhilePlaying) ?? defaults.airbandDeferReleaseWhilePlaying
        self.airbandShowMenuBarBadge = try container.decodeIfPresent(Bool.self, forKey: .airbandShowMenuBarBadge) ?? defaults.airbandShowMenuBarBadge
        self.airbandSelectedOutputUID = try container.decodeIfPresent(String.self, forKey: .airbandSelectedOutputUID)

        self.pipelineTimingExport = try container.decodeIfPresent(Bool.self, forKey: .pipelineTimingExport) ?? defaults.pipelineTimingExport
        self.realtimeFrameDump = try container.decodeIfPresent(Bool.self, forKey: .realtimeFrameDump) ?? defaults.realtimeFrameDump
    }

    /// Combines custom glossary terms and `sttPromptSuffix` into the `prompt` field
    /// sent to `/v1/audio/transcriptions`. Returns `nil` when both are empty.
    var effectiveSTTPrompt: String? {
        let cleanedTerms = customVocabulary
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let suffix = sttPromptSuffix.trimmingCharacters(in: .whitespacesAndNewlines)

        var parts: [String] = []
        if !cleanedTerms.isEmpty {
            parts.append("常用词汇与专有名词: \(cleanedTerms.joined(separator: ", "))")
        }
        if !suffix.isEmpty {
            parts.append(suffix)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n")
    }

    /// Resolves the active system prompt for optional LLM post-processing.
    var effectiveLLMSystemPrompt: String {
        switch llmPreset {
        case .lightClean, .conciseWritten:
            return llmPreset.defaultSystemPrompt
        case .custom:
            let trimmed = llmCustomPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? LLMRewritePreset.lightClean.defaultSystemPrompt : trimmed
        }
    }
}

// MARK: - Keychain & Permissions

/// Logical Keychain item keys managed by `KeychainStoring`.
enum SecretKeyKind: String, CaseIterable, Codable, Sendable {
    case gatewayAPIKey
    case llmAPIKey

    var displayName: String {
        switch self {
        case .gatewayAPIKey: return "voice-gateway API Key"
        case .llmAPIKey: return "LLM 润色 API Key"
        }
    }
}

/// System TCC permissions required for full push-to-talk + auto-paste capability.
enum PermissionKind: String, CaseIterable, Identifiable, Sendable {
    case microphone
    case accessibility
    case inputMonitoring

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .microphone: return "麦克风"
        case .accessibility: return "辅助功能"
        case .inputMonitoring: return "输入监控"
        }
    }
}

/// Point-in-time snapshot of all required macOS TCC permissions.
struct PermissionSnapshot: Equatable, Sendable {
    var microphone: Bool
    var accessibility: Bool
    var inputMonitoring: Bool

    init(
        microphone: Bool = false,
        accessibility: Bool = false,
        inputMonitoring: Bool = false
    ) {
        self.microphone = microphone
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
    }

    subscript(kind: PermissionKind) -> Bool {
        switch kind {
        case .microphone: return microphone
        case .accessibility: return accessibility
        case .inputMonitoring: return inputMonitoring
        }
    }

    var allGranted: Bool {
        microphone && accessibility && inputMonitoring
    }

    /// Minimum set needed to capture Fn/shortcut events and record audio;
    /// without Accessibility, delivery gracefully falls back to `.copiedOnly`.
    var canRecordAndMonitorHotkeys: Bool {
        microphone && inputMonitoring
    }
}

// MARK: - Runtime State & IO Models

/// Outcome of delivering transcribed text to the user's active target.
enum DeliveryOutcome: Codable, Equatable, Hashable, Sendable {
    case pasted
    case copiedOnly(reason: String)
}

/// Visual & behavioral state machine for the floating recording HUD capsule.
enum HUDState: Equatable, Sendable {
    case idle
    case starting(locked: Bool)
    case recording(locked: Bool, startedAt: Date, liveTranscript: String = "")
    case transcribing
    case polishing
    case success(result: DeliveryOutcome, preview: String)
    case error(message: String, canRetry: Bool)
}

/// Live 24 kHz mono signed 16-bit little-endian PCM chunk streamed to Realtime WebSocket STT.
struct AudioPCMChunk: Equatable, Sendable {
    var pcm16Data: Data
    var sampleRate: Int

    init(pcm16Data: Data, sampleRate: Int = 24_000) {
        self.pcm16Data = pcm16Data
        self.sampleRate = sampleRate
    }
}

/// Incremental transcription events emitted by `RealtimeTranscriptionSessionProtocol`.
enum RealtimeTranscriptEvent: Equatable, Sendable {
    case connected
    case delta(String)
    case partialReplace(String)
    case completed(String)
    case error(String)
}

/// Live audio meter frame emitted during active recording for HUD waveform rendering.
struct AudioLevelFrame: Equatable, Sendable {
    var rms: Float
    var bands: [Float]
    var duration: TimeInterval

    init(rms: Float, bands: [Float], duration: TimeInterval) {
        self.rms = rms
        self.bands = bands
        self.duration = duration
    }
}

/// Available audio input device descriptor.
struct AudioDeviceInfo: Identifiable, Equatable, Hashable, Sendable {
    var uid: String
    var name: String
    var isDefault: Bool

    var id: String { uid }

    init(uid: String, name: String, isDefault: Bool) {
        self.uid = uid
        self.name = name
        self.isDefault = isDefault
    }
}

/// Completed audio capture payload formatted for `voice-gateway` STT
/// (recommended: 16 kHz mono 16-bit PCM WAV).
struct RecordingResult: Equatable, Sendable {
    var wavData: Data
    var duration: TimeInterval
    var sampleRate: Int
    var byteCount: Int

    init(wavData: Data, duration: TimeInterval, sampleRate: Int, byteCount: Int) {
        self.wavData = wavData
        self.duration = duration
        self.sampleRate = sampleRate
        self.byteCount = byteCount
    }
}

/// Response returned by `voice-gateway` `/v1/audio/transcriptions`.
struct STTResult: Equatable, Sendable {
    var text: String
    var provider: String?
    var latencyMs: Int

    init(text: String, provider: String?, latencyMs: Int) {
        self.text = text
        self.provider = provider
        self.latencyMs = latencyMs
    }
}

/// Result of probing `voice-gateway` health (`GET /healthz`).
struct GatewayHealthResult: Equatable, Sendable {
    var reachable: Bool
    var statusCode: Int?
    var detail: String
    var latencyMs: Int

    init(reachable: Bool, statusCode: Int?, detail: String, latencyMs: Int) {
        self.reachable = reachable
        self.statusCode = statusCode
        self.detail = detail
        self.latencyMs = latencyMs
    }
}

/// Persisted dictation history item shown in Menu Bar & Settings/History.
struct TranscriptEntry: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var createdAt: Date
    var rawText: String
    var polishedText: String?
    var finalText: String
    var duration: TimeInterval
    var provider: String?
    var sttModel: String
    var mode: TranscriptionMode
    var wasPolished: Bool
    var deliveryOutcome: DeliveryOutcome

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        rawText: String,
        polishedText: String? = nil,
        finalText: String,
        duration: TimeInterval,
        provider: String? = nil,
        sttModel: String,
        mode: TranscriptionMode = .batchHTTP,
        wasPolished: Bool = false,
        deliveryOutcome: DeliveryOutcome
    ) {
        self.id = id
        self.createdAt = createdAt
        self.rawText = rawText
        self.polishedText = polishedText
        self.finalText = finalText
        self.duration = duration
        self.provider = provider
        self.sttModel = sttModel
        self.mode = mode
        self.wasPolished = wasPolished
        self.deliveryOutcome = deliveryOutcome
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.rawText = try container.decode(String.self, forKey: .rawText)
        self.polishedText = try container.decodeIfPresent(String.self, forKey: .polishedText)
        self.finalText = try container.decode(String.self, forKey: .finalText)
        self.duration = try container.decode(TimeInterval.self, forKey: .duration)
        self.provider = try container.decodeIfPresent(String.self, forKey: .provider)
        self.sttModel = try container.decode(String.self, forKey: .sttModel)
        self.mode = try container.decodeIfPresent(TranscriptionMode.self, forKey: .mode) ?? .batchHTTP
        self.wasPolished = try container.decode(Bool.self, forKey: .wasPolished)
        self.deliveryOutcome = try container.decode(DeliveryOutcome.self, forKey: .deliveryOutcome)
    }
}

/// Semantic hotkey events produced by `HotkeyMonitoringServicing`.
enum HotkeyEvent: Equatable, Sendable {
    case holdStarted
    case holdEnded
    case handsFreeToggled
    case cancelPressed
}

// MARK: - App Update Models

/// Semantic version parsed from GitHub release tags (e.g. `macos-v0.1.2`, `v0.1.2`, `0.1.2`).
struct AppSemanticVersion: Comparable, Equatable, Hashable, Codable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init?(parsing raw: String) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["macos-v", "macos-V", "v", "V"] {
            if cleaned.hasPrefix(prefix) {
                cleaned.removeFirst(prefix.count)
                break
            }
        }
        if let dashIdx = cleaned.firstIndex(of: "-") {
            cleaned = String(cleaned[..<dashIdx])
        }
        if let plusIdx = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIdx])
        }

        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              let major = Int(parts[0]),
              let minor = Int(parts[1]) else {
            return nil
        }
        let patch: Int
        if parts.count == 3 {
            guard let parsedPatch = Int(parts[2]) else { return nil }
            patch = parsedPatch
        } else {
            patch = 0
        }
        guard major >= 0, minor >= 0, patch >= 0 else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    var displayString: String {
        "\(major).\(minor).\(patch)"
    }

    static func < (lhs: AppSemanticVersion, rhs: AppSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

/// Metadata for an installable `VoiceInput` DMG release fetched from GitHub Releases.
struct AppUpdateRelease: Equatable, Sendable {
    var tagName: String
    var version: AppSemanticVersion
    var title: String
    var releaseNotes: String
    var htmlURL: URL
    var publishedAt: Date?
    var assetName: String
    var downloadURL: URL
    var assetSizeBytes: Int64
    var expectedSHA256: String?
}

/// UI state machine for checking, downloading, and applying in-app updates.
enum AppUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(checkedAt: Date)
    case available(AppUpdateRelease)
    case downloading(release: AppUpdateRelease, progress: Double)
    case installing(release: AppUpdateRelease, stage: String)
    case failed(message: String, releaseURL: URL?)
}

// MARK: - Errors

/// Shared domain error type with user-facing Chinese messages.
enum VoiceInputError: LocalizedError, Equatable, Sendable {
    case microphonePermissionDenied
    case accessibilityPermissionMissing
    case inputMonitoringPermissionMissing
    case audioEngineFailure(String)
    case recordingTooShort
    case emptyAudioData
    case invalidGatewayURL(String)
    case unauthorized(String)
    case payloadTooLarge(maxMB: Int)
    case gatewayRateLimited(String)
    case gatewayServerError(statusCode: Int, message: String)
    case networkFailure(String)
    case invalidResponse(String)
    case emptyTranscript
    case realtimeConnectionFailed(String)
    case llmRewriteFailed(String)
    case updateFailed(String)
    case keychainError(Int32)
    case storageError(String)

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "未获得麦克风权限，请在“系统设置 → 隐私与安全性 → 麦克风”中允许 VoiceInput。"
        case .accessibilityPermissionMissing:
            return "未获得辅助功能权限，文本已复制到剪贴板，请手动粘贴或开启辅助功能权限。"
        case .inputMonitoringPermissionMissing:
            return "未获得输入监控权限，无法全局监听 Fn/快捷键，请在“系统设置 → 隐私与安全性 → 输入监控”中授权。"
        case .audioEngineFailure(let detail):
            return "音频录制失败：\(detail)"
        case .recordingTooShort:
            return "录音时间过短，未发送转写。"
        case .emptyAudioData:
            return "未采集到有效音频数据。"
        case .invalidGatewayURL(let url):
            return "无效的服务地址：\(url)"
        case .unauthorized(let detail):
            return detail.isEmpty ? "认证失败，请检查 API Key 是否正确。" : "认证失败：\(detail)"
        case .payloadTooLarge(let maxMB):
            return "音频体积超过服务端限制（最大 \(maxMB) MB），请缩短单次录音时长。"
        case .gatewayRateLimited(let detail):
            return detail.isEmpty ? "语音网关当前通道额度已耗尽或触发限流，请稍后再试。" : "服务限流：\(detail)"
        case .gatewayServerError(let statusCode, let message):
            return message.isEmpty
                ? "语音网关返回错误（HTTP \(statusCode)）。"
                : "语音网关错误（HTTP \(statusCode)）：\(message)"
        case .networkFailure(let detail):
            return "网络连接失败：\(detail)"
        case .invalidResponse(let detail):
            return "无法解析服务端响应：\(detail)"
        case .emptyTranscript:
            return "未识别到有效语音内容。"
        case .realtimeConnectionFailed(let detail):
            return detail.isEmpty
                ? "Realtime 实时语音连接失败，请检查网关地址与 Realtime 通道配置。"
                : "Realtime 实时语音连接失败：\(detail)"
        case .llmRewriteFailed(let detail):
            return "LLM 文本润色失败：\(detail)"
        case .updateFailed(let detail):
            return "应用更新失败：\(detail)"
        case .keychainError(let status):
            return "钥匙串读写失败（状态码 \(status)）。"
        case .storageError(let detail):
            return "本地数据存储失败：\(detail)"
        }
    }
}

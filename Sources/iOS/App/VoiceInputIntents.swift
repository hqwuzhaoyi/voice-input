import AppIntents
import Foundation

/// Activates the background audio keep-alive session so `VoiceInputKeyboard` records in-place.
struct EnableBackgroundVoiceSessionIntent: AppIntent {
    static let title: LocalizedStringResource = "开启后台语音会话"
    static let description = IntentDescription("点亮后台音频保活，让键盘内直接原地语音输入。")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !VOICEINPUT_EXTENSION
        await IOSVoiceCoordinator.shared.setBackgroundSessionEnabled(true)
        if IOSVoiceCoordinator.shared.isBackgroundSessionActive {
            IOSVoiceCoordinator.shared.sessionActivatedFromKeyboard = true
        }
        #endif
        return .result()
    }
}

/// Shared AppIntent executed by Shortcuts, Action Button, Lock Screen, and Control Center.
struct StartVoiceDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "开始语音听写"
    static let description = IntentDescription("使用 VoiceInput 开始录音并转为文字。")
    static let openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !VOICEINPUT_EXTENSION
        await IOSVoiceCoordinator.shared.startRecording()
        #endif
        return .result()
    }
}

/// Stops an active Live Activity / background recording from the Dynamic Island or Lock Screen.
struct StopVoiceDictationIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "停止语音听写"

    func perform() async throws -> some IntentResult {
        SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Command.stopRecord)
        return .result()
    }
}

/// Ends the background audio session cleanly from the Live Activity.
struct EndBackgroundSessionIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "关闭后台语音会话"

    func perform() async throws -> some IntentResult {
        SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Command.endSession)
        return .result()
    }
}

#if !VOICEINPUT_EXTENSION
struct VoiceInputShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartVoiceDictationIntent(),
            phrases: [
                "用 \(.applicationName) 语音听写",
                "打开 \(.applicationName) 录音"
            ],
            shortTitle: "语音听写",
            systemImageName: "waveform"
        )

        AppShortcut(
            intent: EnableBackgroundVoiceSessionIntent(),
            phrases: [
                "开启 \(.applicationName) 后台语音",
                "激活 \(.applicationName) 语音键盘"
            ],
            shortTitle: "开启后台语音",
            systemImageName: "mic.badge.plus"
        )
    }
}
#endif


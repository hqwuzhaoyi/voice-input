import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct VoiceInputWidgetsBundle: WidgetBundle {
    var body: some Widget {
        VoiceInputLiveActivity()
        if #available(iOS 18.0, *) {
            VoiceInputControlWidget()
        }
    }
}

struct VoiceInputLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: VoiceInputActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: phaseSymbol(context.state.phase))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(phaseTint(context.state.phase))

                VStack(alignment: .leading, spacing: 2) {
                    Text(phaseHeadline(context.state))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    if !context.state.liveTranscript.isEmpty {
                        Text(context.state.liveTranscript)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.white.opacity(0.82))
                            .lineLimit(2)
                    }
                }

                Spacer()

                if context.state.phase == .recording {
                    Button(intent: StopVoiceDictationIntent()) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(VoiceInputTheme.danger))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(intent: EndBackgroundSessionIntent()) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.white.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            .activityBackgroundTint(VoiceInputTheme.hudSurface)
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(phaseTint(context.state.phase))
                            .frame(width: 8, height: 8)
                        Text(context.state.modeLabel)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.phase == .recording {
                        Button(intent: StopVoiceDictationIntent()) {
                            Image(systemName: "stop.circle.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(VoiceInputTheme.danger)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button(intent: EndBackgroundSessionIntent()) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(
                        context.state.liveTranscript.isEmpty
                            ? phaseHeadline(context.state)
                            : context.state.liveTranscript
                    )
                    .font(.system(size: 13))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(phaseTint(context.state.phase))
            } compactTrailing: {
                Circle()
                    .fill(phaseTint(context.state.phase))
                    .frame(width: 7, height: 7)
            } minimal: {
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(phaseTint(context.state.phase))
            }
        }
    }

    private func phaseSymbol(_ phase: VoiceInputActivityAttributes.ContentState.Phase) -> String {
        switch phase {
        case .standby: return "waveform"
        case .recording: return "mic.fill"
        case .processing: return "ellipsis.circle"
        case .done: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private func phaseTint(_ phase: VoiceInputActivityAttributes.ContentState.Phase) -> Color {
        switch phase {
        case .standby: return VoiceInputTheme.emerald
        case .recording: return VoiceInputTheme.danger
        case .processing: return .white
        case .done: return VoiceInputTheme.emerald
        case .error: return VoiceInputTheme.warning
        }
    }

    private func phaseHeadline(_ state: VoiceInputActivityAttributes.ContentState) -> String {
        switch state.phase {
        case .standby: return "后台会话就绪"
        case .recording: return "正在听写 · \(state.elapsedSeconds)s"
        case .processing: return "识别中…"
        case .done: return "已复制到剪贴板"
        case .error: return "听写失败"
        }
    }
}

@available(iOS 18.0, *)
struct VoiceInputControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.shawn.voiceinput.ios.dictate-control") {
            ControlWidgetButton(action: StartVoiceDictationIntent()) {
                Label("语音听写", systemImage: "waveform")
            }
        }
        .displayName("VoiceInput 听写")
        .description("一键启动实时语音听写。")
    }
}

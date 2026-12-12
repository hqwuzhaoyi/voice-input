import SwiftUI
import UIKit

/// Main iOS dictation canvas styled with the same monochrome obsidian craft as the macOS HUD and popover.
struct IOSDictationView: View {
    @Bindable var coordinator: IOSVoiceCoordinator

    @State private var showRawForSuccess = false
    @State private var copiedSuccess = false
    @State private var showCompletionBadge = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var badgeResetTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                topStatusRow
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 12)

                controlsBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)

                Rectangle()
                    .fill(VoiceInputTheme.hairlineBorder)
                    .frame(height: 1)

                stageContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 16)
                    .animation(.spring(response: 0.24, dampingFraction: 0.86), value: stageAnimationPhase)

                bottomActionBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("VoiceInput")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: coordinator.state) { _, newValue in
            showRawForSuccess = false
            copiedSuccess = false
            if case .success = newValue {
                showCompletionBadge = true
                badgeResetTask?.cancel()
                badgeResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(650))
                    guard !Task.isCancelled else { return }
                    withAnimation(EmilMotion.ease) {
                        showCompletionBadge = false
                    }
                }
            } else {
                badgeResetTask?.cancel()
                showCompletionBadge = false
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            badgeResetTask?.cancel()
        }
    }

    // MARK: - Top Status Row

    private var topStatusRow: some View {
        HStack(spacing: 10) {
            Button {
                Task { await coordinator.testGatewayConnection() }
            } label: {
                HStack(spacing: 6) {
                    if coordinator.isTestingGateway {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Circle()
                            .fill(gatewayDotColor)
                            .frame(width: 7, height: 7)
                    }

                    Text(gatewayStatusText)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(gatewayTextColor)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .circular)
                        .fill(VoiceInputTheme.subtleSurface)
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                Task { await coordinator.toggleBackgroundSession() }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(coordinator.isBackgroundSessionActive ? VoiceInputTheme.emerald : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    Text(coordinator.isBackgroundSessionActive ? "后台会话中" : "后台会话")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(coordinator.isBackgroundSessionActive ? .primary : .secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .circular)
                        .fill(
                            coordinator.isBackgroundSessionActive
                                ? VoiceInputTheme.emerald.opacity(0.12)
                                : VoiceInputTheme.subtleSurface
                        )
                )
                .overlay(
                    Capsule(style: .circular)
                        .strokeBorder(
                            coordinator.isBackgroundSessionActive
                                ? VoiceInputTheme.emerald.opacity(0.32)
                                : VoiceInputTheme.hairlineBorder,
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var gatewayDotColor: Color {
        guard let health = coordinator.gatewayHealth else { return .secondary.opacity(0.6) }
        return health.reachable ? VoiceInputTheme.emerald : VoiceInputTheme.danger
    }

    private var gatewayStatusText: String {
        if coordinator.isTestingGateway { return "检测中" }
        guard let health = coordinator.gatewayHealth else { return "未连接" }
        return health.reachable ? "\(health.latencyMs)ms" : "离线"
    }

    private var gatewayTextColor: Color {
        guard let health = coordinator.gatewayHealth else { return .secondary }
        return health.reachable ? .primary : VoiceInputTheme.danger
    }

    // MARK: - Controls

    private var controlsBar: some View {
        VStack(spacing: 8) {
            IOSModeSegmentedControl(selection: $coordinator.settings.transcriptionMode)

            HStack(spacing: 8) {
                IOSLanguageCell(language: $coordinator.settings.language)
                IOSPolishCell(isOn: $coordinator.settings.enableLLMRewrite)
            }
        }
    }

    // MARK: - Live Stage

    private var stageAnimationPhase: Int {
        switch coordinator.state {
        case .idle: return 0
        case .starting: return 1
        case .recording: return 2
        case .transcribing: return 3
        case .polishing: return 4
        case .success: return 5
        case .error: return 6
        }
    }

    @ViewBuilder
    private var stageContent: some View {
        switch coordinator.state {
        case .idle:
            if coordinator.sessionActivatedFromKeyboard && coordinator.isBackgroundSessionActive {
                keyboardSessionReadyView
                    .transition(.opacity)
            } else if let latest = coordinator.history.first {
                ScrollView {
                    transcriptResultCard(entry: latest)
                        .padding(.top, 16)
                }
            } else {
                emptyStageView
            }

        case .starting:
            IOSAppRecordingHUDCard(
                isStarting: true,
                levels: coordinator.audioLevels,
                duration: 0,
                isRealtimeMode: coordinator.settings.transcriptionMode == .realtimeWS,
                isRealtimeConnected: false,
                liveTranscript: ""
            )
            .transition(.opacity)

        case .recording(let liveTranscript):
            IOSAppRecordingHUDCard(
                isStarting: false,
                levels: coordinator.audioLevels,
                duration: coordinator.recordingDuration,
                isRealtimeMode: coordinator.settings.transcriptionMode == .realtimeWS,
                isRealtimeConnected: coordinator.isRealtimeConnected,
                liveTranscript: liveTranscript
            )
            .transition(.opacity)

        case .transcribing:
            processingStageView(isPolishing: false)
                .transition(.opacity)

        case .polishing:
            processingStageView(isPolishing: true)
                .transition(.opacity)

        case .success(let entry):
            ScrollView {
                transcriptResultCard(entry: entry)
                    .padding(.top, 16)
            }

        case .error(let message, let canRetry):
            errorStageView(message: message, canRetry: canRetry)
        }
    }

    private var keyboardSessionReadyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 32, weight: .semibold))
                .foregroundStyle(VoiceInputTheme.emerald)

            Text("后台语音已就绪")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)

            Text("点左上角返回原 App，即可在键盘内直接轻点说话")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)

            Button("留在当前页听写") {
                withAnimation(EmilMotion.ease) {
                    coordinator.sessionActivatedFromKeyboard = false
                }
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.top, 4)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(VoiceInputTheme.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
        )
    }

    private var emptyStageView: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.tertiary)
            Text("准备就绪")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private func processingStageView(isPolishing: Bool) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(.white)

            if isPolishing {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.88))
            }

            Text(isPolishing ? "AI 润色中…" : "识别中…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.92))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            Capsule(style: .circular)
                .fill(VoiceInputTheme.hudSurface)
        )
        .overlay(
            Capsule(style: .circular)
                .strokeBorder(VoiceInputTheme.hudRim, lineWidth: 1)
        )
    }

    private func transcriptResultCard(entry: TranscriptEntry) -> some View {
        let displayed = (showRawForSuccess ? entry.rawText : entry.finalText)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(entry.createdAt, format: .dateTime.hour().minute())
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)

                Text("·")
                    .foregroundStyle(.tertiary)

                Text(VoiceInputFormatting.compactSeconds(entry.duration))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()

                if entry.wasPolished {
                    Button {
                        showRawForSuccess.toggle()
                    } label: {
                        Text(showRawForSuccess ? "原文" : "润色")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(showRawForSuccess ? Color.secondary : Color.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule(style: .circular)
                                    .fill(showRawForSuccess ? VoiceInputTheme.subtleSurface : Color.accentColor.opacity(0.12))
                            )
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    copyText(displayed)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedSuccess ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(copiedSuccess ? "已复制" : "复制")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(copiedSuccess ? VoiceInputTheme.emerald : .primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .circular)
                            .fill(copiedSuccess ? VoiceInputTheme.emerald.opacity(0.14) : VoiceInputTheme.subtleSurface)
                    )
                    .overlay(
                        Capsule(style: .circular)
                            .strokeBorder(
                                copiedSuccess ? VoiceInputTheme.emerald.opacity(0.35) : VoiceInputTheme.hairlineBorder,
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)

                ShareLink(item: displayed) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                }
            }

            Text(displayed)
                .font(.system(size: 16))
                .foregroundStyle(.primary)
                .lineSpacing(5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(VoiceInputTheme.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
        )
    }

    private func errorStageView(message: String, canRetry: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 24))
                .foregroundStyle(VoiceInputTheme.danger)

            Text(message)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            if canRetry {
                Button("重试") {
                    Task { await coordinator.retryLastFailed() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.primary)
            }
        }
        .padding(20)
    }

    // MARK: - Bottom Action Bar

    private var orbMode: EmilOrbMode {
        if showCompletionBadge {
            return .success
        }
        switch coordinator.state {
        case .starting:
            return .starting
        case .recording:
            return .recording
        case .transcribing:
            return .processing(isPolishing: false)
        case .polishing:
            return .processing(isPolishing: true)
        case .idle, .success, .error:
            return .idle
        }
    }

    private var bottomHintText: String {
        switch coordinator.state {
        case .starting:
            return "正在启动麦克风…"
        case .recording:
            return "录音中 · 轻点黑色停止钮结束并转写"
        case .transcribing:
            return "识别中…"
        case .polishing:
            return "AI 润色中…"
        case .idle, .success, .error:
            return "轻点下方麦克风开始说话"
        }
    }

    private var bottomActionBar: some View {
        let showLeftCancel = coordinator.isStartingOrRecording

        return VStack(spacing: 10) {
            Text(bottomHintText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            HStack(spacing: 40) {
                Button {
                    UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                    Task { await coordinator.cancelRecording() }
                } label: {
                    EmilCircularActionButton(
                        primarySystemImage: "xmark",
                        secondarySystemImage: "xmark",
                        showSecondary: false,
                        style: .neutral
                    )
                }
                .buttonStyle(.plain)
                .opacity(showLeftCancel ? 1 : 0)
                .scaleEffect(showLeftCancel ? 1 : 0.86)
                .allowsHitTesting(showLeftCancel)
                .animation(EmilMotion.ease, value: showLeftCancel)

                Button {
                    guard !isBusyProcessing else { return }
                    if showCompletionBadge {
                        badgeResetTask?.cancel()
                        showCompletionBadge = false
                    }
                    let style: UIImpactFeedbackGenerator.FeedbackStyle = coordinator.isStartingOrRecording ? .light : .medium
                    UIImpactFeedbackGenerator(style: style).impactOccurred()
                    Task { await coordinator.toggleRecording() }
                } label: {
                    EmilLargeOrbView(
                        orbSize: 84,
                        mode: orbMode,
                        levels: coordinator.audioLevels,
                        isPressed: false
                    )
                    .opacity(isBusyProcessing ? 0.90 : 1.0)
                }
                .buttonStyle(EmilOrbPressButtonStyle())
                .disabled(isBusyProcessing)

                Color.clear
                    .frame(width: 52, height: 52)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var isBusyProcessing: Bool {
        switch coordinator.state {
        case .transcribing, .polishing:
            return true
        case .idle, .starting, .recording, .success, .error:
            return false
        }
    }

    private func copyText(_ text: String) {
        UIPasteboard.general.string = text
        withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
            copiedSuccess = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                copiedSuccess = false
            }
        }
    }
}

// MARK: - Subviews

private struct IOSModeSegmentedControl: View {
    @Binding var selection: TranscriptionMode

    @Namespace private var thumbNamespace
    @Environment(\.colorScheme) private var colorScheme

    private let options: [(mode: TranscriptionMode, title: String)] = [
        (.batchHTTP, "HTTP"),
        (.realtimeWS, "Realtime")
    ]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.mode) { option in
                let isSelected = selection == option.mode
                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                        selection = option.mode
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white)
                                    .shadow(
                                        color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.08),
                                        radius: 2,
                                        x: 0,
                                        y: 1
                                    )
                                    .matchedGeometryEffect(id: "iosModeThumb", in: thumbNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .frame(height: 36)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.065))
        )
    }
}

private struct IOSLanguageCell: View {
    @Binding var language: SpeechLanguage

    var body: some View {
        Menu {
            ForEach(SpeechLanguage.allCases) { lang in
                Button {
                    language = lang
                } label: {
                    if language == lang {
                        Label(lang.displayName, systemImage: "checkmark")
                    } else {
                        Text(lang.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Text(language.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(VoiceInputTheme.subtleSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
            )
        }
    }
}

private struct IOSPolishCell: View {
    @Binding var isOn: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("AI 润色")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isOn ? .primary : .secondary)

                Spacer(minLength: 4)

                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule(style: .circular)
                        .fill(isOn ? Color.primary.opacity(0.84) : Color.primary.opacity(0.16))
                        .frame(width: 26, height: 15)

                    Circle()
                        .fill((colorScheme == .dark && isOn) ? Color.black : Color.white)
                        .frame(width: 11, height: 11)
                        .padding(2)
                }
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(VoiceInputTheme.subtleSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

import SwiftUI

/// Compact Menu Bar Popover (`~356pt` wide) for quick mode switching, gateway status,
/// recent transcripts, and launching Settings/History.
struct MenuBarPopoverView: View {
    @Bindable var coordinator: AppCoordinator
    var onOpenSettings: (() -> Void)?

    @Environment(\.openWindow) private var openWindow
    @State private var showingRawForIDs: Set<UUID> = []

    private var isRecording: Bool {
        if case .recording = coordinator.hudState { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 12)

            if !coordinator.permissions.allGranted {
                permissionWarningBanner
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }

            if case .available(let release) = coordinator.updateState {
                updateAvailableBanner(release: release)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }

            quickControlsSection
                .padding(.horizontal, 14)
                .padding(.bottom, 12)

            Rectangle()
                .fill(VoiceInputTheme.hairlineBorder)
                .frame(height: 1)

            recentTranscriptsSection
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

            Rectangle()
                .fill(VoiceInputTheme.hairlineBorder)
                .frame(height: 1)

            footerSection
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .frame(width: 356)
        .background(.regularMaterial)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("VoiceInput")
                    .font(.system(size: 13.5, weight: .semibold))
            }

            Spacer(minLength: 4)

            gatewayStatusPill

            Text(activeTriggerLabel)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    Capsule(style: .continuous)
                        .fill(VoiceInputTheme.subtleSurface)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                )
        }
    }

    private var gatewayStatusPill: some View {
        Button {
            Task { await coordinator.testGatewayConnection() }
        } label: {
            HStack(spacing: 5) {
                if coordinator.isTestingGateway {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Circle()
                        .fill(gatewayDotColor)
                        .frame(width: 6.5, height: 6.5)
                }

                Text(gatewayStatusText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(gatewayTextColor)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill(gatewayBackgroundColor)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(gatewayBorderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("点击测试 voice-gateway 连通性")
    }

    private var gatewayDotColor: Color {
        guard let health = coordinator.gatewayHealth else { return .secondary.opacity(0.6) }
        return health.reachable ? VoiceInputTheme.emerald : VoiceInputTheme.danger
    }

    private var gatewayStatusText: String {
        if coordinator.isTestingGateway { return "检测中" }
        guard let health = coordinator.gatewayHealth else { return "未检测" }
        return health.reachable ? "已连接 · \(health.latencyMs)ms" : "离线"
    }

    private var gatewayTextColor: Color {
        guard let health = coordinator.gatewayHealth else { return .secondary }
        return health.reachable ? .primary : VoiceInputTheme.danger
    }

    private var gatewayBackgroundColor: Color {
        guard let health = coordinator.gatewayHealth else { return VoiceInputTheme.subtleSurface }
        return health.reachable
            ? VoiceInputTheme.emerald.opacity(0.11)
            : VoiceInputTheme.danger.opacity(0.10)
    }

    private var gatewayBorderColor: Color {
        guard let health = coordinator.gatewayHealth else { return VoiceInputTheme.hairlineBorder }
        return health.reachable
            ? VoiceInputTheme.emerald.opacity(0.28)
            : VoiceInputTheme.danger.opacity(0.28)
    }

    private var activeTriggerLabel: String {
        if coordinator.settings.enableFnHoldToTalk {
            return coordinator.settings.enableFnDoubleTapLock ? "Fn 长按/双击" : "Fn 长按"
        }
        if coordinator.settings.fallbackShortcut != .none {
            return coordinator.settings.fallbackShortcut.displayLabel
        }
        return "手动触发"
    }

    // MARK: - Permission Banner

    private var permissionWarningBanner: some View {
        let missing = PermissionKind.allCases
            .filter { !coordinator.permissions[$0] }
            .map(\.displayName)
            .joined(separator: "、")

        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 13))
                .foregroundStyle(VoiceInputTheme.warning)

            Text("缺少\(missing)权限")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer()

            Button("去授权") {
                openSettingsTab(.permissions)
            }
            .font(.system(size: 11.5, weight: .semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(VoiceInputTheme.warning.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(VoiceInputTheme.warning.opacity(0.28), lineWidth: 1)
        )
    }

    private func updateAvailableBanner(release: AppUpdateRelease) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color.accentColor)

            Text("发现新版本 v\(release.version.displayString)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer()

            Button("前往更新") {
                openSettingsTab(.general)
            }
            .font(.system(size: 11.5, weight: .semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: - Quick Controls

    private var quickControlsSection: some View {
        VStack(spacing: 9) {
            Picker("识别模式", selection: $coordinator.settings.transcriptionMode) {
                Text("标准 HTTP").tag(TranscriptionMode.batchHTTP)
                Text("实时 Realtime").tag(TranscriptionMode.realtimeWS)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Picker("语言", selection: $coordinator.settings.language) {
                        ForEach(SpeechLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }

                Spacer()

                Toggle(isOn: $coordinator.settings.enableLLMRewrite) {
                    Text("AI 润色")
                        .font(.system(size: 12, weight: .medium))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(VoiceInputTheme.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
        )
    }

    // MARK: - Recent Transcripts

    private var recentTranscriptsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("最近转写")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if !coordinator.history.isEmpty {
                    Text("\(min(coordinator.history.count, 5)) / \(coordinator.history.count)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            if coordinator.history.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "mic.badge.plus")
                        .font(.system(size: 18))
                        .foregroundStyle(.tertiary)
                    Text("按住 Fn 说话，松开即自动粘贴")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(coordinator.history.prefix(5))) { entry in
                        recentEntryRow(entry)
                    }
                }
            }
        }
    }

    private func recentEntryRow(_ entry: TranscriptEntry) -> some View {
        let showRaw = showingRawForIDs.contains(entry.id)
        let displayedText = (showRaw ? entry.rawText : entry.finalText)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(entry.createdAt, format: .dateTime.hour().minute())
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)

                Text(VoiceInputFormatting.compactSeconds(entry.duration))
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)

                modeProviderBadge(for: entry)

                Spacer(minLength: 4)

                if entry.wasPolished {
                    Button {
                        if showRaw {
                            showingRawForIDs.remove(entry.id)
                        } else {
                            showingRawForIDs.insert(entry.id)
                        }
                    } label: {
                        Text(showRaw ? "原文" : "润色")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(showRaw ? Color.secondary : Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(showRaw ? VoiceInputTheme.subtleSurface : Color.accentColor.opacity(0.12))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("切换查看原文 / 润色结果")
                }

                CopyFeedbackButton(textToCopy: displayedText, compact: true)
            }

            Text(displayedText)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(VoiceInputTheme.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
        )
    }

    private func modeProviderBadge(for entry: TranscriptEntry) -> some View {
        let modeText = entry.mode == .realtimeWS ? "Realtime" : "HTTP"
        let label: String = if let provider = entry.provider, !provider.isEmpty {
            "\(modeText) · \(provider)"
        } else {
            modeText
        }

        return Text(label)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack(spacing: 8) {
            if isRecording {
                Button {
                    Task { await coordinator.stopManualRecording() }
                } label: {
                    Label("停止录音", systemImage: "stop.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(VoiceInputTheme.danger)

                Button {
                    Task { await coordinator.cancelRecording() }
                } label: {
                    Text("取消")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button {
                    Task { await coordinator.startManualRecording() }
                } label: {
                    Label("测试录音", systemImage: "mic.fill")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Spacer()

            Button("设置与历史…") {
                openSettingsTab(.general)
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("退出")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func openSettingsTab(_ tab: SettingsTab) {
        coordinator.selectedSettingsTab = tab
        if let onOpenSettings {
            onOpenSettings()
        } else {
            openWindow(id: "settings")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
}

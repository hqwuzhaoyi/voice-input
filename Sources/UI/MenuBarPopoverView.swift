import AppKit
import SwiftUI

/// Compact Menu Bar Popover (`308pt` wide) with tactile controls and click-to-copy history rows.
struct MenuBarPopoverView: View {
    @Bindable var coordinator: AppCoordinator
    var onOpenSettings: (() -> Void)?

    @Environment(\.openWindow) private var openWindow

    private var isStarting: Bool {
        if case .starting = coordinator.hudState { return true }
        return false
    }

    private var isRecording: Bool {
        if case .recording = coordinator.hudState { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if !coordinator.permissions.allGranted {
                permissionWarningBanner
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }

            if case .available(let release) = coordinator.updateState {
                updateAvailableBanner(release: release)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }

            quickControlsSection
                .padding(.horizontal, 12)
                .padding(.bottom, 10)

            hairlineDivider

            recentTranscriptsSection
                .padding(.vertical, 4)

            hairlineDivider

            footerSection
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
        }
        .frame(width: 308)
        .background(.regularMaterial)
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(VoiceInputTheme.hairlineBorder)
            .frame(height: 1)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 6) {
            PopoverGatewayStatusButton(
                isTesting: coordinator.isTestingGateway,
                health: coordinator.gatewayHealth
            ) {
                Task { await coordinator.testGatewayConnection() }
            }
            .padding(.leading, -7)

            Spacer(minLength: 4)

            if isStarting {
                ProgressView()
                    .controlSize(.mini)

                PopoverIconButton(systemImage: "xmark", help: "取消启动") {
                    Task { await coordinator.cancelRecording() }
                }
            } else if isRecording {
                Button {
                    Task { await coordinator.stopManualRecording() }
                } label: {
                    Label("停止", systemImage: "stop.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .tint(VoiceInputTheme.danger)

                PopoverIconButton(systemImage: "xmark", help: "取消录音") {
                    Task { await coordinator.cancelRecording() }
                }
            } else {
                PopoverIconButton(systemImage: "mic.fill", help: "开始录音") {
                    Task { await coordinator.startManualRecording() }
                }
            }

            PopoverIconButton(systemImage: "gearshape", help: "设置") {
                openSettingsTab(.general)
            }
            .padding(.trailing, -5)
        }
    }

    // MARK: - Conditional Banners

    private var permissionWarningBanner: some View {
        let missing = PermissionKind.allCases
            .filter { !coordinator.permissions[$0] }
            .map(\.displayName)
            .joined(separator: "、")

        return HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(VoiceInputTheme.warning)

            Text("缺少\(missing)权限")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button("授权") {
                openSettingsTab(.permissions)
            }
            .font(.system(size: 11, weight: .semibold))
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .tint(VoiceInputTheme.warning)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(VoiceInputTheme.warning.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(VoiceInputTheme.warning.opacity(0.24), lineWidth: 1)
        )
    }

    private func updateAvailableBanner(release: AppUpdateRelease) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(Color.accentColor)

            Text("v\(release.version.displayString)")
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button("更新") {
                openSettingsTab(.general)
            }
            .font(.system(size: 11, weight: .semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.accentColor.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 1)
        )
    }

    // MARK: - Quick Controls

    private var quickControlsSection: some View {
        VStack(spacing: 8) {
            PopoverModeControl(selection: $coordinator.settings.transcriptionMode)

            HStack(spacing: 8) {
                PopoverLanguageMenu(language: $coordinator.settings.language)
                PopoverPolishToggle(isOn: $coordinator.settings.enableLLMRewrite)
            }

            if coordinator.airband.shouldShowInPopover {
                PopoverAirbandControl(coordinator: coordinator) {
                    openSettingsTab(.headset)
                }
            }
        }
    }

    // MARK: - Recent Transcripts

    private var recentTranscriptsSection: some View {
        Group {
            if coordinator.history.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "mic")
                        .font(.system(size: 16))
                        .foregroundStyle(.tertiary)
                    Text("按住 Fn 开始说话")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
            } else {
                let recentEntries = Array(coordinator.history.prefix(4))
                VStack(spacing: 0) {
                    ForEach(Array(recentEntries.enumerated()), id: \.element.id) { index, entry in
                        PopoverTranscriptRow(entry: entry)
                            .padding(.horizontal, 6)

                        if index < recentEntries.count - 1 {
                            Rectangle()
                                .fill(VoiceInputTheme.hairlineBorder)
                                .frame(height: 1)
                                .padding(.horizontal, 12)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Footer Menu

    private var footerSection: some View {
        VStack(spacing: 1) {
            PopoverMenuRow(
                title: "历史记录…",
                trailingText: coordinator.history.isEmpty ? nil : "\(coordinator.history.count)"
            ) {
                openSettingsTab(.history)
            }

            PopoverMenuRow(title: "设置…", trailingText: "⌘,") {
                openSettingsTab(.general)
            }

            Rectangle()
                .fill(VoiceInputTheme.hairlineBorder)
                .frame(height: 1)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)

            PopoverMenuRow(title: "退出", trailingText: "⌘Q", isMuted: true) {
                NSApplication.shared.terminate(nil)
            }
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

// MARK: - Popover Subviews

private struct PopoverGatewayStatusButton: View {
    let isTesting: Bool
    let health: GatewayHealthResult?
    let action: () -> Void

    @State private var isHovered = false

    private var dotColor: Color {
        guard let health else { return .secondary.opacity(0.6) }
        return health.reachable ? VoiceInputTheme.emerald : VoiceInputTheme.danger
    }

    private var statusText: String {
        if isTesting { return "检测中" }
        guard let health else { return "未连接" }
        return health.reachable ? "\(health.latencyMs)ms" : "离线"
    }

    private var textColor: Color {
        guard let health else { return .secondary }
        return health.reachable ? .primary : VoiceInputTheme.danger
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isTesting {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                }

                Text(statusText)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(textColor)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .circular)
                    .fill(isHovered ? VoiceInputTheme.hoverFill : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("测试网关连接")
    }
}

private struct PopoverIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovered ? VoiceInputTheme.hoverFill : .clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

private struct PopoverModeControl: View {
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
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 25)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.white)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(
                                                Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.05),
                                                lineWidth: 0.5
                                            )
                                    )
                                    .shadow(
                                        color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.08),
                                        radius: 2,
                                        x: 0,
                                        y: 1
                                    )
                                    .matchedGeometryEffect(id: "modeThumb", in: thumbNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.065))
        )
    }
}

private struct PopoverLanguageMenu: View {
    @Binding var language: SpeechLanguage

    @State private var isHovered = false

    var body: some View {
        ZStack {
            HStack(spacing: 5) {
                Image(systemName: "globe")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)

                Text(language.displayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9)
            .allowsHitTesting(false)

            Menu {
                ForEach(SpeechLanguage.allCases) { lang in
                    Button {
                        language = lang
                    } label: {
                        HStack {
                            Text(lang.displayName)
                            if language == lang {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
        }
        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHovered ? VoiceInputTheme.hoverFill : VoiceInputTheme.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
        )
        .onHover { isHovered = $0 }
    }
}

private struct PopoverPolishToggle: View {
    @Binding var isOn: Bool

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text("AI 润色")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isOn ? .primary : .secondary)

                Spacer(minLength: 4)

                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule(style: .circular)
                        .fill(isOn ? Color.primary.opacity(0.82) : Color.primary.opacity(0.16))
                        .frame(width: 24, height: 14)

                    Circle()
                        .fill((colorScheme == .dark && isOn) ? Color.black : Color.white)
                        .frame(width: 10, height: 10)
                        .padding(2)
                }
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered ? VoiceInputTheme.hoverFill : VoiceInputTheme.subtleSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct PopoverAirbandControl: View {
    @Bindable var coordinator: AppCoordinator
    let onOpenHeadsetSettings: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var airband: AirbandController {
        coordinator.airband
    }

    private var isOn: Bool {
        coordinator.settings.airbandEnabled
    }

    private var statusColor: Color {
        switch airband.state {
        case .activeHighStereo:
            return VoiceInputTheme.emerald
        case .activeLowOrDegraded, .pendingAudioPause, .blockedByBluetoothHID:
            return VoiceInputTheme.warning
        default:
            return .secondary
        }
    }

    private var headsetSymbol: String {
        airband.selectedHeadset?.symbolName ?? "airpodspro"
    }

    private var headsetName: String {
        airband.selectedHeadset?.name ?? "AirPods"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if airband.headsets.count > 1 {
                    Menu {
                        ForEach(airband.headsets) { device in
                            Button {
                                coordinator.settings.airbandSelectedOutputUID = device.outputUID
                            } label: {
                                HStack {
                                    Text(device.name)
                                    if device.outputUID == airband.selectedHeadset?.outputUID {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                        Divider()
                        Button("耳机设置…", action: onOpenHeadsetSettings)
                    } label: {
                        headsetLabel(showChevron: true)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                } else {
                    Button(action: onOpenHeadsetSettings) {
                        headsetLabel(showChevron: false)
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 4)

                if airband.state.isTransitioning {
                    ProgressView()
                        .controlSize(.mini)
                }

                Text(airband.state.shortBadgeText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(statusColor)
                    .lineLimit(1)

                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                        coordinator.settings.airbandEnabled.toggle()
                    }
                } label: {
                    ZStack(alignment: isOn ? .trailing : .leading) {
                        Capsule(style: .circular)
                            .fill(isOn ? Color.primary.opacity(0.82) : Color.primary.opacity(0.16))
                            .frame(width: 24, height: 14)

                        Circle()
                            .fill((colorScheme == .dark && isOn) ? Color.black : Color.white)
                            .frame(width: 10, height: 10)
                            .padding(2)
                    }
                    .opacity(airband.canToggle ? 1 : 0.45)
                }
                .buttonStyle(.plain)
                .disabled(!airband.canToggle)
                .help("48 kHz 高品质立体声与即时麦克风")
            }
            .padding(.horizontal, 9)
            .frame(minHeight: 30)

            if let notice = airband.contextualNotice {
                Rectangle()
                    .fill(VoiceInputTheme.hairlineBorder)
                    .frame(height: 1)

                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(VoiceInputTheme.warning)

                    Text(notice)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if airband.needsMicrophonePermissionNotice {
                        Button("授权") {
                            coordinator.openSystemSettings(for: .microphone)
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(VoiceInputTheme.warning)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHovered ? VoiceInputTheme.hoverFill : VoiceInputTheme.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
        )
        .onHover { isHovered = $0 }
    }

    private func headsetLabel(showChevron: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: headsetSymbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(statusColor)

            Text(headsetName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if showChevron {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct PopoverTranscriptRow: View {
    let entry: TranscriptEntry

    @State private var isHovered = false
    @State private var showRaw = false
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    private var displayedText: String {
        (showRaw ? entry.rawText : entry.finalText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Button(action: copyRowText) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(displayedText)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .lineSpacing(1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 4) {
                        Text(entry.createdAt, format: .dateTime.hour().minute())
                        Text("·")
                        Text(VoiceInputFormatting.compactSeconds(entry.duration))
                    }
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .trailing, spacing: 4) {
                if copied {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(VoiceInputTheme.emerald)
                } else if isHovered {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }

                if entry.wasPolished && (isHovered || showRaw) {
                    Button {
                        showRaw.toggle()
                    } label: {
                        Text(showRaw ? "原文" : "润色")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(showRaw ? Color.secondary : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("切换查看原文 / 润色结果")
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? VoiceInputTheme.hoverFill : .clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onDisappear { resetTask?.cancel() }
    }

    private func copyRowText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(displayedText, forType: .string)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
            copied = true
        }
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                copied = false
            }
        }
    }
}

private struct PopoverMenuRow: View {
    let title: String
    var trailingText: String?
    var isMuted: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(isMuted ? .secondary : .primary)

                Spacer()

                if let trailingText {
                    Text(trailingText)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isHovered ? VoiceInputTheme.hoverFill : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

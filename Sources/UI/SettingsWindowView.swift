import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Native macOS Settings & History window (`680 × 500`) with 4 primary sidebar items
/// and a bottom status entry for Permissions & Diagnostics.
struct SettingsWindowView: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 2) {
                ForEach(SettingsTab.primaryTabs) { tab in
                    SidebarTabButton(
                        tab: tab,
                        isSelected: coordinator.selectedSettingsTab == tab
                    ) {
                        coordinator.selectedSettingsTab = tab
                    }
                }

                Spacer()
            }
            .padding(8)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(VoiceInputTheme.hairlineBorder)
                        .frame(height: 1)

                    SidebarStatusButton(
                        permissions: coordinator.permissions,
                        hotkeyEngineRunning: coordinator.hotkeyEngineRunning,
                        version: coordinator.currentAppVersion,
                        isSelected: coordinator.selectedSettingsTab == .permissions
                    ) {
                        coordinator.selectedSettingsTab = .permissions
                    }
                    .padding(8)
                }
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 164, max: 184)
        } detail: {
            Group {
                switch coordinator.selectedSettingsTab {
                case .general:
                    GeneralSettingsTab(coordinator: coordinator)
                case .headset:
                    HeadsetSettingsTab(coordinator: coordinator)
                case .gateway:
                    GatewaySettingsTab(coordinator: coordinator)
                case .vocabularyAndLLM:
                    VocabularyAndLLMTab(coordinator: coordinator)
                case .history:
                    HistorySettingsTab(coordinator: coordinator)
                case .permissions:
                    PermissionsSettingsTab(coordinator: coordinator)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 660, idealWidth: 680, minHeight: 480, idealHeight: 500)
    }
}

private struct SidebarTabButton: View {
    let tab: SettingsTab
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: tab.systemImage)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.62))
                    .frame(width: 18)

                Text(tab.title)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(.primary)

                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.accentColor.opacity(0.14)
                            : (isHovered ? VoiceInputTheme.hoverFill : .clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct SidebarStatusButton: View {
    let permissions: PermissionSnapshot
    let hotkeyEngineRunning: Bool
    let version: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var missingCount: Int {
        PermissionKind.allCases.filter { !permissions[$0] }.count
    }

    private var isHealthy: Bool {
        permissions.allGranted && hotkeyEngineRunning
    }

    private var dotColor: Color {
        permissions.allGranted
            ? (isHealthy ? VoiceInputTheme.emerald : VoiceInputTheme.warning)
            : VoiceInputTheme.warning
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)

                if permissions.allGranted {
                    Text("就绪")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 4)

                    Text("v\(version)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                } else {
                    Text("缺 \(missingCount) 项权限")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(VoiceInputTheme.warning)
                        .lineLimit(1)

                    Spacer(minLength: 4)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.accentColor.opacity(0.14)
                            : (isHovered ? VoiceInputTheme.hoverFill : .clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("权限与诊断")
    }
}

// MARK: - 1. General (常规)

private struct GeneralSettingsTab: View {
    @Bindable var coordinator: AppCoordinator

    private enum FallbackPreset: String, CaseIterable, Identifiable {
        case none
        case rightOption
        case rightCommand
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: return "未设置"
            case .rightOption: return "右 Option (⌥)"
            case .rightCommand: return "右 Command (⌘)"
            case .custom: return "自定义组合键"
            }
        }
    }

    private var selectedFallbackPreset: FallbackPreset {
        switch coordinator.settings.fallbackShortcut {
        case .none: return .none
        case .rightOption: return .rightOption
        case .rightCommand: return .rightCommand
        case .keyCombo: return .custom
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SettingsGroup(title: "触发") {
                    SettingsRow(title: "按住 Fn / Globe 说话") {
                        Toggle("", isOn: $coordinator.settings.enableFnHoldToTalk)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    InsetDivider()

                    SettingsRow(title: "双击 Fn 锁定免提") {
                        Toggle("", isOn: $coordinator.settings.enableFnDoubleTapLock)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    InsetDivider()

                    SettingsRow(title: "备用快捷键") {
                        HStack(spacing: 8) {
                            Picker("备用快捷键", selection: Binding(
                                get: { selectedFallbackPreset },
                                set: { newPreset in
                                    switch newPreset {
                                    case .none:
                                        coordinator.settings.fallbackShortcut = .none
                                    case .rightOption:
                                        coordinator.settings.fallbackShortcut = .rightOption
                                    case .rightCommand:
                                        coordinator.settings.fallbackShortcut = .rightCommand
                                    case .custom:
                                        if case .keyCombo = coordinator.settings.fallbackShortcut {
                                            break
                                        }
                                        coordinator.settings.fallbackShortcut = .keyCombo(
                                            keyCode: UInt16(kVK_Space),
                                            modifiers: UInt64(NSEvent.ModifierFlags.option.rawValue),
                                            displayLabel: "⌥Space"
                                        )
                                    }
                                }
                            )) {
                                ForEach(FallbackPreset.allCases) { preset in
                                    Text(preset.title).tag(preset)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 145)

                            if case .keyCombo = coordinator.settings.fallbackShortcut {
                                ShortcutRecorderButton(shortcut: $coordinator.settings.fallbackShortcut)
                            }
                        }
                    }

                    if coordinator.settings.fallbackShortcut != .none {
                        InsetDivider()

                        SettingsRow(title: "备用触发方式") {
                            Picker("备用触发方式", selection: $coordinator.settings.fallbackMode) {
                                ForEach(FallbackTriggerMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 180)
                        }
                    }
                }

                SettingsGroup(title: "输入与界面") {
                    SettingsRow(title: "麦克风") {
                        HStack(spacing: 6) {
                            Picker("麦克风", selection: $coordinator.settings.selectedInputDeviceUID) {
                                Text("系统默认").tag(String?.none)
                                ForEach(coordinator.availableDevices) { device in
                                    Text(device.isDefault ? "\(device.name) (默认)" : device.name)
                                        .tag(Optional(device.uid))
                                }
                            }
                            .labelsHidden()
                            .frame(width: 205)

                            Button {
                                Task { await coordinator.refreshDevices() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("刷新麦克风列表")
                        }
                    }

                    InsetDivider()

                    SettingsRow(title: "悬浮条位置") {
                        Picker("悬浮条位置", selection: $coordinator.settings.hudPosition) {
                            Text("底部").tag(HUDPosition.bottomCenter)
                            Text("顶部").tag(HUDPosition.topCenter)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 136)
                    }

                    InsetDivider()

                    SettingsRow(title: "粘贴后恢复剪贴板") {
                        Toggle("", isOn: $coordinator.settings.restoreClipboardAfterPaste)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    InsetDivider()

                    SettingsRow(title: "提示音") {
                        Toggle("", isOn: $coordinator.settings.playSoundEffects)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    InsetDivider()

                    SettingsRow(title: "录音时自动暂停媒体") {
                        Toggle("", isOn: $coordinator.settings.autoPauseMediaWhileRecording)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    InsetDivider()

                    SettingsRow(title: "登录时启动") {
                        Toggle("", isOn: $coordinator.settings.launchAtLogin)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }

                SoftwareUpdateGroup(coordinator: coordinator)
            }
            .padding(20)
        }
    }
}

private struct SoftwareUpdateGroup: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        SettingsGroup(title: "更新") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("v\(coordinator.currentAppVersion)")
                            .font(.system(size: 13, weight: .medium).monospacedDigit())

                        if let statusText = nonIdleStatusText {
                            Text(statusText)
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(statusColor)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 10)

                    actionControls
                }

                if case .downloading(_, let progress) = coordinator.updateState {
                    HStack(spacing: 10) {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }

                if case .available(let release) = coordinator.updateState,
                   !release.releaseNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("v\(release.version.displayString)")
                                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("GitHub") {
                                NSWorkspace.shared.open(release.htmlURL)
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11.5))
                        }

                        Text(release.releaseNotes)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            InsetDivider()

            SettingsRow(title: "自动检查更新") {
                Toggle("", isOn: $coordinator.settings.autoCheckForUpdates)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
    }

    private var nonIdleStatusText: String? {
        switch coordinator.updateState {
        case .idle:
            return nil
        case .checking:
            return "检查中…"
        case .upToDate(let checkedAt):
            let formatted = checkedAt.formatted(date: .omitted, time: .shortened)
            return "已是最新 · \(formatted)"
        case .available(let release):
            let sizeMB = Double(release.assetSizeBytes) / (1024 * 1024)
            let sizeText = release.assetSizeBytes > 0 ? String(format: " · %.1f MB", sizeMB) : ""
            return "新版本 v\(release.version.displayString)\(sizeText)"
        case .downloading(let release, _):
            return "下载 v\(release.version.displayString)…"
        case .installing(_, let stage):
            return stage
        case .failed(let message, _):
            return message
        }
    }

    private var statusColor: Color {
        switch coordinator.updateState {
        case .available:
            return .accentColor
        case .upToDate:
            return VoiceInputTheme.emerald
        case .failed:
            return VoiceInputTheme.danger
        case .idle, .checking, .downloading, .installing:
            return .secondary
        }
    }

    @ViewBuilder
    private var actionControls: some View {
        switch coordinator.updateState {
        case .idle, .upToDate:
            Button("检查更新") {
                Task { await coordinator.checkForUpdates(userInitiated: true) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

        case .checking:
            ProgressView()
                .controlSize(.small)

        case .available:
            HStack(spacing: 6) {
                Button("重检") {
                    Task { await coordinator.checkForUpdates(userInitiated: true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("下载更新") {
                    coordinator.installAvailableUpdate()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

        case .downloading:
            Button("取消") {
                coordinator.cancelUpdateDownload()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

        case .installing:
            ProgressView()
                .controlSize(.small)

        case .failed(_, let releaseURL):
            HStack(spacing: 6) {
                if let releaseURL {
                    Button("前往下载") {
                        NSWorkspace.shared.open(releaseURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("重试") {
                    coordinator.installAvailableUpdate()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }
}

// MARK: - 2. Headset / Airband (耳机)

private struct HeadsetSettingsTab: View {
    @Bindable var coordinator: AppCoordinator

    private var airband: AirbandController {
        coordinator.airband
    }

    private var statusColor: Color {
        switch airband.state {
        case .activeHighStereo:
            return VoiceInputTheme.emerald
        case .activeLowOrDegraded, .pendingAudioPause, .blockedByBluetoothHID, .pendingMicReset:
            return VoiceInputTheme.warning
        case .off, .noSupportedDevice, .enabling, .disabling, .pausedForIdleOrLock:
            return .secondary
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SettingsGroup(
                    title: "蓝牙耳机",
                    footer: "支持 AirPods Pro 2+、AirPods 4 与 AirPods Max 2（macOS 26+ Apple Silicon）。"
                ) {
                    HStack(spacing: 10) {
                        Image(systemName: airband.selectedHeadset?.symbolName ?? "airpodspro")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(statusColor)
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(airband.selectedHeadset?.name ?? "未连接支持的 AirPods")
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)

                            Text(airband.deviceSubtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        if airband.state.isTransitioning {
                            ProgressView()
                                .controlSize(.small)
                        }

                        Text(airband.state.badgeText)
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule(style: .circular)
                                    .fill(statusColor.opacity(0.12))
                            )

                        Toggle("", isOn: $coordinator.settings.airbandEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(!airband.canToggle)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)

                    if let notice = airband.contextualNotice {
                        InsetDivider()

                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(VoiceInputTheme.warning)

                            Text(notice)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)

                            Spacer(minLength: 8)

                            if airband.needsMicrophonePermissionNotice {
                                Button("打开设置") {
                                    coordinator.openSystemSettings(for: .microphone)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }

                    if airband.headsets.count > 1 {
                        InsetDivider()

                        SettingsRow(title: "目标耳机") {
                            Picker("目标耳机", selection: Binding(
                                get: {
                                    coordinator.settings.airbandSelectedOutputUID
                                        ?? airband.selectedHeadset?.outputUID
                                        ?? ""
                                },
                                set: { newUID in
                                    coordinator.settings.airbandSelectedOutputUID = newUID.isEmpty ? nil : newUID
                                }
                            )) {
                                ForEach(airband.headsets) { device in
                                    Text(device.name).tag(device.outputUID)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 210)
                        }
                    }
                } headerAccessory: {
                    Button {
                        airband.refreshDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("刷新蓝牙耳机状态")
                }

                SettingsGroup(title: "高品质立体声") {
                    SettingsRow(
                        title: "即时麦克风（<100ms）",
                        note: airband.isKeeperHolding ? "链路已预热" : nil
                    ) {
                        Toggle("", isOn: $coordinator.settings.airbandPrewarmMic)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    InsetDivider()

                    SettingsRow(title: "连接时自动启用") {
                        Toggle("", isOn: $coordinator.settings.airbandAutoEnableOnConnect)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    InsetDivider()

                    SettingsRow(title: "在菜单栏显示采样率") {
                        Toggle("", isOn: $coordinator.settings.airbandShowMenuBarBadge)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }

                SettingsGroup(title: "省电与暂停") {
                    SettingsRow(title: "闲置时暂停") {
                        Picker("闲置时暂停", selection: $coordinator.settings.airbandIdleTimeout) {
                            ForEach(AirbandIdleTimeout.allCases) { option in
                                Text(option.displayName).tag(option)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 130)
                    }

                    if coordinator.settings.airbandIdleTimeout != .never {
                        InsetDivider()

                        SettingsRow(title: "播放时保持启用") {
                            Toggle("", isOn: $coordinator.settings.airbandDeferReleaseWhilePlaying)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }

                    InsetDivider()

                    SettingsRow(title: "睡眠时暂停") {
                        Toggle("", isOn: $coordinator.settings.airbandPauseOnSleep)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    InsetDivider()

                    SettingsRow(title: "锁定屏幕时暂停") {
                        Toggle("", isOn: $coordinator.settings.airbandPauseOnScreenLock)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }

                SettingsGroup(title: "协议诊断") {
                    if let device = airband.selectedHeadset {
                        diagnosticValueRow(title: "配置文件", value: device.profileLabel)
                        InsetDivider()
                        diagnosticValueRow(title: "采样率", value: device.formattedSampleRate)
                        InsetDivider()
                        diagnosticValueRow(title: "HAL 标志位", value: device.halFlagsSummary)
                        InsetDivider()
                        diagnosticValueRow(
                            title: "设备 ID",
                            value: "out \(device.outputDeviceID) · in \(device.inputDeviceID.map(String.init) ?? "—")"
                        )

                        if !airband.connectedHIDDevices.isEmpty {
                            InsetDivider()
                            diagnosticValueRow(
                                title: "蓝牙 HID",
                                value: airband.connectedHIDDevices.joined(separator: "、")
                            )
                        }
                    } else {
                        Text("连接蓝牙耳机后显示 CoreAudio HAL 状态")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    }
                }

                SettingsGroup(title: "Airband 日志") {
                    if airband.eventLogs.isEmpty {
                        Text("暂无日志")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(airband.eventLogs.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(10)
                        }
                        .frame(maxHeight: 130)
                    }
                } headerAccessory: {
                    if !airband.eventLogs.isEmpty {
                        HStack(spacing: 8) {
                            CopyFeedbackButton(
                                textToCopy: airband.eventLogs.joined(separator: "\n"),
                                compact: true
                            )

                            Button {
                                airband.clearEventLog()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("清空 Airband 日志")
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func diagnosticValueRow(title: String, value: String) -> some View {
        SettingsRow(title: title) {
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

// MARK: - 3. Gateway & Recognition (服务)

private struct GatewaySettingsTab: View {
    @Bindable var coordinator: AppCoordinator

    private static let httpPresets = [
        "whisper-1",
        "gemini-3.8-flash",
        "gpt-transcribe",
        "asr-1.0",
        "mimo-v2.6-pro"
    ]

    private static let realtimePresets = [
        "gpt-realtime-2.1-mini",
        "gpt-realtime-2.1",
        "gpt-realtime",
        "gpt-4o-transcribe"
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SettingsGroup(title: "voice-gateway") {
                    SettingsRow(title: "服务地址") {
                        TextField("http://127.0.0.1:8091", text: $coordinator.settings.gatewayBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .frame(width: 260)
                    }

                    InsetDivider()

                    SettingsRow(title: "API Key") {
                        SecureField("可选 · 保存在钥匙串", text: $coordinator.gatewayAPIKey)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                    }

                    InsetDivider()

                    HStack(spacing: 10) {
                        GatewayTestButton(
                            isTesting: coordinator.isTestingGateway,
                            health: coordinator.gatewayHealth
                        ) {
                            Task { await coordinator.testGatewayConnection() }
                        }

                        if let health = coordinator.gatewayHealth, !health.reachable {
                            Text(health.detail)
                                .font(.system(size: 11.5))
                                .foregroundStyle(VoiceInputTheme.danger)
                                .lineLimit(2)
                        }

                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                }

                SettingsGroup(title: "识别") {
                    SettingsRow(title: "模式") {
                        Picker("模式", selection: $coordinator.settings.transcriptionMode) {
                            Text("HTTP").tag(TranscriptionMode.batchHTTP)
                            Text("Realtime").tag(TranscriptionMode.realtimeWS)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 180)
                    }

                    InsetDivider()

                    SettingsRow(title: "语言") {
                        Picker("语言", selection: $coordinator.settings.language) {
                            ForEach(SpeechLanguage.allCases) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 140)
                    }

                    InsetDivider()

                    ModelSelectorRow(
                        title: "HTTP 模型",
                        selectedModel: $coordinator.settings.sttModel,
                        presets: Self.httpPresets
                    )

                    InsetDivider()

                    ModelSelectorRow(
                        title: "Realtime 模型",
                        selectedModel: $coordinator.settings.realtimeModel,
                        presets: Self.realtimePresets
                    )

                    if coordinator.settings.transcriptionMode == .realtimeWS {
                        InsetDivider()

                        SettingsRow(title: "失败时回退 HTTP") {
                            Toggle("", isOn: $coordinator.settings.realtimeFallbackToHTTP)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }
                }
            }
            .padding(20)
        }
    }
}

// MARK: - 3. Vocabulary & AI Rewrite (润色)

private struct VocabularyAndLLMTab: View {
    @Bindable var coordinator: AppCoordinator

    @State private var newTerm: String = ""
    @State private var showBatchSheet: Bool = false
    @State private var batchInput: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SettingsGroup(title: "词库") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            TextField("添加专有名词，回车确认", text: $newTerm)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { addSingleTerm() }

                            Button("添加") {
                                addSingleTerm()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            Button("批量") {
                                showBatchSheet.toggle()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if showBatchSheet {
                            VStack(alignment: .leading, spacing: 6) {
                                TextEditor(text: $batchInput)
                                    .font(.system(size: 12.5))
                                    .frame(height: 68)
                                    .padding(4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(Color(nsColor: .textBackgroundColor))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                                    )

                                HStack {
                                    Text("换行或逗号分隔")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.tertiary)

                                    Spacer()

                                    Button("取消") {
                                        showBatchSheet = false
                                        batchInput = ""
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button("导入") {
                                        addBatchTerms()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)

                    if !coordinator.settings.customVocabulary.isEmpty {
                        InsetDivider()

                        ChipFlowLayout(spacing: 6) {
                            ForEach(coordinator.settings.customVocabulary, id: \.self) { term in
                                HStack(spacing: 5) {
                                    Text(term)
                                        .font(.system(size: 12, weight: .medium))
                                    Button {
                                        coordinator.settings.customVocabulary.removeAll { $0 == term }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule(style: .circular)
                                        .fill(Color(nsColor: .controlBackgroundColor))
                                )
                                .overlay(
                                    Capsule(style: .circular)
                                        .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                                )
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                    }

                    InsetDivider()

                    SettingsRow(title: "附加提示") {
                        TextField("可选 · 如保留英文术语大小写", text: $coordinator.settings.sttPromptSuffix)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                    }
                }

                SettingsGroup(title: "AI 润色") {
                    SettingsRow(title: "启用 AI 润色") {
                        Toggle("", isOn: $coordinator.settings.enableLLMRewrite)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    if coordinator.settings.enableLLMRewrite {
                        InsetDivider()

                        SettingsRow(title: "Base URL") {
                            TextField("https://api.openai.com/v1", text: $coordinator.settings.llmBaseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5, design: .monospaced))
                                .frame(width: 250)
                        }

                        InsetDivider()

                        SettingsRow(title: "API Key") {
                            SecureField("sk-... · 钥匙串", text: $coordinator.llmAPIKey)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 250)
                        }

                        InsetDivider()

                        SettingsRow(title: "模型") {
                            TextField("gpt-4o-mini", text: $coordinator.settings.llmModel)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5, design: .monospaced))
                                .frame(width: 200)
                        }

                        InsetDivider()

                        SettingsRow(title: "风格") {
                            Picker("风格", selection: $coordinator.settings.llmPreset) {
                                Text("轻度").tag(LLMRewritePreset.lightClean)
                                Text("书面").tag(LLMRewritePreset.conciseWritten)
                                Text("自定义").tag(LLMRewritePreset.custom)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 196)
                        }

                        if coordinator.settings.llmPreset == .custom {
                            InsetDivider()

                            TextEditor(text: $coordinator.settings.llmCustomPrompt)
                                .font(.system(size: 12.5))
                                .frame(height: 78)
                                .padding(6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color(nsColor: .textBackgroundColor))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                                )
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                        }

                        InsetDivider()

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Button {
                                    Task { await coordinator.testLLMConnection() }
                                } label: {
                                    HStack(spacing: 6) {
                                        if coordinator.isTestingLLM {
                                            ProgressView().controlSize(.mini)
                                        } else {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 10))
                                        }
                                        Text(coordinator.isTestingLLM ? "测试中…" : "测试润色")
                                            .font(.system(size: 12, weight: .medium))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(coordinator.isTestingLLM)

                                Spacer()
                            }

                            if let output = coordinator.llmTestResult {
                                Text(output)
                                    .font(.system(size: 12))
                                    .foregroundStyle(output.hasPrefix("测试失败") ? VoiceInputTheme.danger : .primary)
                                    .padding(9)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(
                                                output.hasPrefix("测试失败")
                                                    ? VoiceInputTheme.danger.opacity(0.08)
                                                    : VoiceInputTheme.emerald.opacity(0.09)
                                            )
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(
                                                output.hasPrefix("测试失败")
                                                    ? VoiceInputTheme.danger.opacity(0.25)
                                                    : VoiceInputTheme.emerald.opacity(0.25),
                                                lineWidth: 1
                                            )
                                    )
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                    }
                }
            }
            .padding(20)
        }
    }

    private func addSingleTerm() {
        let cleaned = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if !coordinator.settings.customVocabulary.contains(cleaned) {
            coordinator.settings.customVocabulary.append(cleaned)
        }
        newTerm = ""
    }

    private func addBatchTerms() {
        let separators = CharacterSet(charactersIn: ",，、;\n")
        let terms = batchInput
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for term in terms where !coordinator.settings.customVocabulary.contains(term) {
            coordinator.settings.customVocabulary.append(term)
        }
        batchInput = ""
        showBatchSheet = false
    }
}

// MARK: - 4. History (历史)

private struct HistorySettingsTab: View {
    @Bindable var coordinator: AppCoordinator

    private enum FilterKind: String, CaseIterable, Identifiable {
        case all
        case realtime
        case polished

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "全部"
            case .realtime: return "Realtime"
            case .polished: return "已润色"
            }
        }
    }

    @State private var searchText: String = ""
    @State private var filter: FilterKind = .all
    @State private var selectedID: UUID?
    @State private var showClearConfirm: Bool = false

    private var filteredEntries: [TranscriptEntry] {
        coordinator.history.filter { entry in
            switch filter {
            case .all: break
            case .realtime:
                guard entry.mode == .realtimeWS else { return false }
            case .polished:
                guard entry.wasPolished else { return false }
            }

            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return true }
            return entry.finalText.localizedCaseInsensitiveContains(q)
                || entry.rawText.localizedCaseInsensitiveContains(q)
                || (entry.provider?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    private var selectedEntry: TranscriptEntry? {
        if let selectedID, let match = filteredEntries.first(where: { $0.id == selectedID }) {
            return match
        }
        return filteredEntries.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField("搜索…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(minWidth: 140, maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                )

                Picker("过滤", selection: $filter) {
                    ForEach(FilterKind.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(coordinator.history.isEmpty)
                .help("清空全部")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Divider()

            if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text(coordinator.history.isEmpty ? "暂无听写记录" : "无匹配记录")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    if !coordinator.history.isEmpty {
                        Button("重置") {
                            searchText = ""
                            filter = .all
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    List(filteredEntries, selection: $selectedID) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text(entry.createdAt, format: .dateTime.month().day().hour().minute())
                                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)

                                if entry.wasPolished {
                                    Circle()
                                        .fill(Color.accentColor)
                                        .frame(width: 5, height: 5)
                                }

                                Spacer()

                                Text(VoiceInputFormatting.compactSeconds(entry.duration))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }

                            Text(entry.finalText)
                                .font(.system(size: 12.5))
                                .lineLimit(2)
                        }
                        .padding(.vertical, 2)
                        .tag(entry.id)
                    }
                    .listStyle(.inset)
                    .frame(minWidth: 205, idealWidth: 220, maxWidth: 250)

                    if let entry = selectedEntry {
                        historyDetailPane(entry)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
        }
        .alert("确认清空所有历史记录？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空全部", role: .destructive) {
                Task { await coordinator.clearHistory() }
            }
        } message: {
            Text("将删除本地保存的 \(coordinator.history.count) 条记录。")
        }
    }

    private func historyDetailPane(_ entry: TranscriptEntry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.createdAt, format: .dateTime.month().day().hour().minute().second())
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        Text(detailMetadataLine(entry))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 6)

                    CopyFeedbackButton(textToCopy: entry.finalText, compact: true)

                    Button(role: .destructive) {
                        Task { await coordinator.deleteHistoryEntry(id: entry.id) }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("删除")
                }

                if entry.wasPolished, let polished = entry.polishedText {
                    comparisonBox(title: "润色后", text: polished, highlight: true)
                    comparisonBox(title: "原文", text: entry.rawText, highlight: false)
                } else {
                    comparisonBox(title: "转写", text: entry.finalText, highlight: true)
                }
            }
            .padding(16)
        }
    }

    private func comparisonBox(title: String, text: String, highlight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(highlight ? .primary : .secondary)
                Spacer()
                CopyFeedbackButton(textToCopy: text, compact: true)
            }

            Text(text)
                .font(.system(size: 13))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineSpacing(3.5)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(highlight ? VoiceInputTheme.subtleSurface : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
        )
    }

    private func detailMetadataLine(_ entry: TranscriptEntry) -> String {
        var parts = [
            VoiceInputFormatting.compactSeconds(entry.duration),
            entry.mode == .realtimeWS ? "Realtime" : "HTTP",
            entry.sttModel
        ]
        if let provider = entry.provider,
           !provider.isEmpty,
           !(entry.mode == .realtimeWS && provider.caseInsensitiveCompare("realtime") == .orderedSame) {
            parts.append(provider)
        }
        switch entry.deliveryOutcome {
        case .pasted:
            parts.append("已粘贴")
        case .copiedOnly(let reason):
            parts.append("仅复制（\(reason)）")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 5. Permissions & Diagnostics (权限与诊断)

private struct PermissionsSettingsTab: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SettingsGroup(
                    title: "系统权限",
                    footer: "若按 Fn 弹出表情面板，请前往「系统设置 → 键盘」将按下 🌐 键设为「不执行任何操作」。"
                ) {
                    permissionRow(
                        kind: .microphone,
                        icon: "mic.fill",
                        granted: coordinator.permissions.microphone,
                        onRequest: { Task { await coordinator.requestMicrophonePermission() } }
                    )

                    InsetDivider()

                    permissionRow(
                        kind: .accessibility,
                        icon: "hand.point.up.left.fill",
                        granted: coordinator.permissions.accessibility,
                        onRequest: { Task { await coordinator.requestAccessibilityPermission() } }
                    )

                    InsetDivider()

                    permissionRow(
                        kind: .inputMonitoring,
                        icon: "keyboard.badge.ellipsis",
                        granted: coordinator.permissions.inputMonitoring,
                        onRequest: { Task { await coordinator.requestInputMonitoringPermission() } }
                    )
                } headerAccessory: {
                    Button {
                        Task { await coordinator.refreshPermissions() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("刷新权限状态")
                }

                SettingsGroup(title: "诊断") {
                    SettingsRow(title: "热键监听") {
                        statusPill(
                            text: coordinator.hotkeyEngineRunning ? "运行中" : "未运行",
                            ok: coordinator.hotkeyEngineRunning
                        )
                    }

                    InsetDivider()

                    SettingsRow(title: "输入设备") {
                        Text("\(coordinator.availableDevices.count)")
                            .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                SettingsGroup(title: "运行日志") {
                    if coordinator.diagnosticLogs.isEmpty {
                        Text("暂无日志")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(coordinator.diagnosticLogs.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(10)
                        }
                        .frame(maxHeight: 130)
                    }
                } headerAccessory: {
                    if !coordinator.diagnosticLogs.isEmpty {
                        HStack(spacing: 8) {
                            CopyFeedbackButton(
                                textToCopy: coordinator.diagnosticLogs.joined(separator: "\n"),
                                compact: true
                            )

                            Button {
                                coordinator.clearDiagnosticLogs()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("清空日志")
                        }
                    }
                }
            }
            .padding(20)
        }
        .task {
            guard !coordinator.isPreviewMode else { return }
            await coordinator.refreshPermissions()
        }
    }

    private func permissionRow(
        kind: PermissionKind,
        icon: String,
        granted: Bool,
        onRequest: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(granted ? VoiceInputTheme.emerald : VoiceInputTheme.warning)
                .frame(width: 20)

            Text(kind.displayName)
                .font(.system(size: 13, weight: .medium))

            statusPill(text: granted ? "已授权" : "未授权", ok: granted)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if !granted {
                    Button("请求", action: onRequest)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }

                Button("设置") {
                    coordinator.openSystemSettings(for: kind)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 36)
    }

    private func statusPill(text: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark" : "exclamationmark")
                .font(.system(size: 9, weight: .bold))
            Text(text)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(ok ? VoiceInputTheme.emerald : VoiceInputTheme.warning)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule(style: .circular)
                .fill((ok ? VoiceInputTheme.emerald : VoiceInputTheme.warning).opacity(0.13))
        )
    }
}

// MARK: - Reusable Components

private struct SettingsGroup<Content: View, HeaderAccessory: View>: View {
    let title: String?
    let footer: String?
    @ViewBuilder let content: Content
    @ViewBuilder let headerAccessory: HeaderAccessory

    init(
        title: String? = nil,
        footer: String? = nil,
        @ViewBuilder content: () -> Content,
        @ViewBuilder headerAccessory: () -> HeaderAccessory
    ) {
        self.title = title
        self.footer = footer
        self.content = content()
        self.headerAccessory = headerAccessory()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if title != nil || HeaderAccessory.self != EmptyView.self {
                HStack(alignment: .center) {
                    if let title {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    headerAccessory
                }
                .padding(.horizontal, 4)
            }

            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(VoiceInputTheme.subtleSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
            )

            if let footer {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .padding(.horizontal, 4)
            }
        }
    }
}

private extension SettingsGroup where HeaderAccessory == EmptyView {
    init(
        title: String? = nil,
        footer: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.init(title: title, footer: footer, content: content) {
            EmptyView()
        }
    }
}

private struct InsetDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, 14)
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                if let note {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 10)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 36)
    }
}

/// Tactile Gateway test button morphing from Spinner into emerald `✓ 已连通 · 12ms` pill.
private struct GatewayTestButton: View {
    let isTesting: Bool
    let health: GatewayHealthResult?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isTesting {
                    ProgressView()
                        .controlSize(.mini)
                    Text("检测中…")
                } else if let health, health.reachable {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("已连通 · \(health.latencyMs)ms")
                        .monospacedDigit()
                } else if let health, !health.reachable {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                    Text("重测连接")
                } else {
                    Image(systemName: "bolt.horizontal.circle")
                        .font(.system(size: 11.5, weight: .medium))
                    Text("测试连接")
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                Capsule(style: .circular)
                    .fill(backgroundColor)
            )
            .overlay(
                Capsule(style: .circular)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isTesting)
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: isTesting)
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: health?.reachable)
    }

    private var foregroundColor: Color {
        if isTesting { return .primary }
        guard let health else { return .primary }
        return health.reachable ? VoiceInputTheme.emerald : VoiceInputTheme.danger
    }

    private var backgroundColor: Color {
        if isTesting { return VoiceInputTheme.subtleSurface }
        guard let health else { return Color.accentColor.opacity(0.12) }
        return health.reachable
            ? VoiceInputTheme.emerald.opacity(0.14)
            : VoiceInputTheme.danger.opacity(0.12)
    }

    private var borderColor: Color {
        if isTesting { return VoiceInputTheme.hairlineBorder }
        guard let health else { return Color.accentColor.opacity(0.32) }
        return health.reachable
            ? VoiceInputTheme.emerald.opacity(0.35)
            : VoiceInputTheme.danger.opacity(0.35)
    }
}

/// Model selector supporting preset choices plus inline custom model name editing.
private struct ModelSelectorRow: View {
    let title: String
    @Binding var selectedModel: String
    let presets: [String]

    private var isCustom: Bool {
        !presets.contains(selectedModel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: title) {
                Picker(title, selection: Binding(
                    get: { isCustom ? "__custom__" : selectedModel },
                    set: { value in
                        if value != "__custom__" {
                            selectedModel = value
                        } else if presets.contains(selectedModel) {
                            selectedModel = ""
                        }
                    }
                )) {
                    ForEach(presets, id: \.self) { model in
                        Text(model).tag(model)
                    }
                    Text("自定义…").tag("__custom__")
                }
                .labelsHidden()
                .frame(width: 200)
            }

            if isCustom {
                HStack(spacing: 8) {
                    Text("模型 ID")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    TextField("输入模型名称", text: $selectedModel)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .frame(width: 200)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 9)
            }
        }
    }
}

/// Interactive key combination recorder capturing `keyCode` and modifier flags cleanly.
private struct ShortcutRecorderButton: View {
    @Binding var shortcut: FallbackShortcut
    @State private var isRecording = false
    @State private var monitorToken: Any?

    var body: some View {
        Button {
            if isRecording {
                stopRecording()
            } else {
                startRecording()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isRecording ? "record.circle" : "command")
                    .font(.system(size: 11))
                Text(isRecording ? "按下组合键…" : shortcut.displayLabel)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(isRecording ? Color.accentColor : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isRecording ? Color.accentColor.opacity(0.12) : VoiceInputTheme.subtleSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isRecording ? Color.accentColor : VoiceInputTheme.hairlineBorder,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        stopRecording()
        isRecording = true
        monitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let relevantModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let keyCode = event.keyCode
            let chars = event.charactersIgnoringModifiers

            if keyCode == UInt16(kVK_Escape) && relevantModifiers.isEmpty {
                Task { @MainActor in
                    stopRecording()
                }
                return nil
            }

            guard !relevantModifiers.isEmpty else {
                return nil
            }

            let label = Self.formatLabel(keyCode: keyCode, modifiers: relevantModifiers, characters: chars)
            let rawModifiers = UInt64(relevantModifiers.rawValue)
            Task { @MainActor in
                shortcut = .keyCombo(keyCode: keyCode, modifiers: rawModifiers, displayLabel: label)
                stopRecording()
            }
            return nil
        }
    }

    private func stopRecording() {
        if let token = monitorToken {
            NSEvent.removeMonitor(token)
            monitorToken = nil
        }
        isRecording = false
    }

    private static func formatLabel(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String?
    ) -> String {
        var prefix = ""
        if modifiers.contains(.control) { prefix += "⌃" }
        if modifiers.contains(.option) { prefix += "⌥" }
        if modifiers.contains(.shift) { prefix += "⇧" }
        if modifiers.contains(.command) { prefix += "⌘" }

        let keyName: String
        switch Int(keyCode) {
        case kVK_Space: keyName = "Space"
        case kVK_Return: keyName = "Return"
        case kVK_Tab: keyName = "Tab"
        case kVK_Delete: keyName = "Delete"
        default:
            let cleaned = (characters ?? "").uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
            keyName = cleaned.isEmpty ? "Key(\(keyCode))" : cleaned
        }
        return prefix + keyName
    }
}

/// Wrapping horizontal flow layout for vocabulary chips.
private struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 440
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(size))
            currentX += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

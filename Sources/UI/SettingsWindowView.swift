import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Native macOS Settings & History window (`780 × 540`) with 5 sidebar sections.
struct SettingsWindowView: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $coordinator.selectedSettingsTab) { tab in
                Label(tab.title, systemImage: tab.systemImage)
                    .font(.system(size: 13))
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 176, ideal: 192, max: 215)
        } detail: {
            Group {
                switch coordinator.selectedSettingsTab {
                case .general:
                    GeneralSettingsTab(coordinator: coordinator)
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
        .frame(minWidth: 780, idealWidth: 780, minHeight: 540, idealHeight: 540)
    }
}

// MARK: - 1. General & Triggers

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
                tabHeader(
                    title: "通用与触发",
                    subtitle: "配置 Fn 快捷键、备用热键、音频输入设备与粘贴行为"
                )

                SettingsSectionCard(title: "快捷键触发") {
                    SettingsRow(
                        title: "按住 Fn / Globe 键说话",
                        subtitle: "长按开始录音，松开自动停止并粘贴到当前光标"
                    ) {
                        Toggle("", isOn: $coordinator.settings.enableFnHoldToTalk)
                            .labelsHidden()
                    }

                    Divider()

                    SettingsRow(
                        title: "双击 Fn 锁定免提录音",
                        subtitle: "快速连按两次 Fn 进入免提状态，再次短按完成"
                    ) {
                        Toggle("", isOn: $coordinator.settings.enableFnDoubleTapLock)
                            .labelsHidden()
                    }

                    Divider()

                    SettingsRow(
                        title: "备用快捷键",
                        subtitle: "适合外接无 Fn 键盘或希望保留系统 Fn 的场景"
                    ) {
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
                            .frame(width: 150)

                            if case .keyCombo = coordinator.settings.fallbackShortcut {
                                ShortcutRecorderButton(shortcut: $coordinator.settings.fallbackShortcut)
                            }
                        }
                    }

                    if coordinator.settings.fallbackShortcut != .none {
                        Divider()

                        SettingsRow(
                            title: "备用键触发方式",
                            subtitle: "选择按住说话或按一下切换开关"
                        ) {
                            Picker("备用触发方式", selection: $coordinator.settings.fallbackMode) {
                                ForEach(FallbackTriggerMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 200)
                        }
                    }
                }

                SettingsSectionCard(title: "音频与界面") {
                    SettingsRow(
                        title: "输入麦克风",
                        subtitle: "切换采集设备或使用系统默认输入"
                    ) {
                        HStack(spacing: 8) {
                            Picker("输入麦克风", selection: $coordinator.settings.selectedInputDeviceUID) {
                                Text("跟随系统默认").tag(String?.none)
                                ForEach(coordinator.availableDevices) { device in
                                    Text(device.isDefault ? "\(device.name) (默认)" : device.name)
                                        .tag(Optional(device.uid))
                                }
                            }
                            .labelsHidden()
                            .frame(width: 220)

                            Button {
                                Task { await coordinator.refreshDevices() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("刷新音频设备列表")
                        }
                    }

                    Divider()

                    SettingsRow(
                        title: "悬浮状态胶囊位置",
                        subtitle: "录音与识别状态提示条在当前屏幕上的锚点"
                    ) {
                        Picker("HUD 位置", selection: $coordinator.settings.hudPosition) {
                            ForEach(HUDPosition.allCases) { pos in
                                Text(pos.displayName).tag(pos)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 220)
                    }

                    Divider()

                    SettingsRow(
                        title: "粘贴后恢复原剪贴板",
                        subtitle: "自动还原触发 Cmd+V 前剪贴板里的原始内容"
                    ) {
                        Toggle("", isOn: $coordinator.settings.restoreClipboardAfterPaste)
                            .labelsHidden()
                    }

                    Divider()

                    SettingsRow(
                        title: "提示音效",
                        subtitle: "开始录音、完成粘贴与出错时播放轻柔系统提示音"
                    ) {
                        Toggle("", isOn: $coordinator.settings.playSoundEffects)
                            .labelsHidden()
                    }

                    Divider()

                    SettingsRow(
                        title: "开机自动启动",
                        subtitle: "登录 macOS 后在菜单栏后台待命"
                    ) {
                        Toggle("", isOn: $coordinator.settings.launchAtLogin)
                            .labelsHidden()
                    }
                }

                SoftwareUpdateCard(coordinator: coordinator)
            }
            .padding(24)
        }
    }
}

// MARK: - Software Update Card

private struct SoftwareUpdateCard: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        SettingsSectionCard(title: "软件更新") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2.5) {
                        Text("当前版本 v\(coordinator.currentAppVersion)")
                            .font(.system(size: 13, weight: .medium).monospacedDigit())

                        Text(statusSubtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(statusColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 12)

                    actionControls
                }

                if case .downloading(_, let progress) = coordinator.updateState {
                    HStack(spacing: 10) {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 38, alignment: .trailing)
                    }
                }

                if case .available(let release) = coordinator.updateState,
                   !release.releaseNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("v\(release.version.displayString) 更新说明")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("在 GitHub 查看") {
                                NSWorkspace.shared.open(release.htmlURL)
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11.5))
                        }

                        Text(release.releaseNotes)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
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

            Divider()

            SettingsRow(
                title: "启动时自动检查更新",
                subtitle: "定期从 GitHub Releases 检测 VoiceInput 新版本"
            ) {
                Toggle("", isOn: $coordinator.settings.autoCheckForUpdates)
                    .labelsHidden()
            }
        }
    }

    private var statusSubtitle: String {
        switch coordinator.updateState {
        case .idle:
            return "从 GitHub Releases 检查并一键安装最新版本"
        case .checking:
            return "正在检查 GitHub Release…"
        case .upToDate(let checkedAt):
            let formatted = checkedAt.formatted(date: .omitted, time: .shortened)
            return "已是最新版本（\(formatted) 已检查）"
        case .available(let release):
            let sizeMB = Double(release.assetSizeBytes) / (1024 * 1024)
            let sizeText = release.assetSizeBytes > 0
                ? String(format: " · %.1f MB", sizeMB)
                : ""
            return "发现新版本 v\(release.version.displayString)\(sizeText)"
        case .downloading(let release, _):
            return "正在下载 v\(release.version.displayString)…"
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
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("检查中")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

        case .available:
            HStack(spacing: 8) {
                Button("重新检查") {
                    Task { await coordinator.checkForUpdates(userInitiated: true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("下载并更新") {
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
            HStack(spacing: 8) {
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

// MARK: - 2. Gateway & Models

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
                tabHeader(
                    title: "网关与模型",
                    subtitle: "连接 voice-gateway，切换标准 HTTP 与实时 Realtime WebSocket 模式"
                )

                SettingsSectionCard(title: "voice-gateway 服务") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("服务地址")
                            .font(.system(size: 13, weight: .medium))

                        TextField("http://127.0.0.1:8091", text: $coordinator.settings.gatewayBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13, design: .monospaced))
                    }

                    Divider()

                    SettingsRow(
                        title: "Gateway API Key",
                        subtitle: "安全保存在 macOS 钥匙串中（网关无鉴权时可留空）"
                    ) {
                        SecureField("sk-vg-...", text: $coordinator.gatewayAPIKey)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 240)
                    }

                    Divider()

                    HStack(spacing: 12) {
                        GatewayTestButton(
                            isTesting: coordinator.isTestingGateway,
                            health: coordinator.gatewayHealth
                        ) {
                            Task { await coordinator.testGatewayConnection() }
                        }

                        if let health = coordinator.gatewayHealth {
                            Text(health.detail)
                                .font(.system(size: 12))
                                .foregroundStyle(health.reachable ? .secondary : VoiceInputTheme.danger)
                                .lineLimit(2)
                        } else {
                            Text("探测 /healthz 与密钥有效性")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }

                        Spacer()
                    }
                }

                SettingsSectionCard(title: "识别模式与模型") {
                    SettingsRow(
                        title: "转录模式",
                        subtitle: "Realtime 模式通过 WebSocket 实时流式上屏，延迟更低"
                    ) {
                        Picker("转录模式", selection: $coordinator.settings.transcriptionMode) {
                            ForEach(TranscriptionMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 280)
                    }

                    Divider()

                    ModelSelectorRow(
                        title: "标准 HTTP 模型",
                        subtitle: "用于 /v1/audio/transcriptions（也是 Realtime 降级模型）",
                        selectedModel: $coordinator.settings.sttModel,
                        presets: Self.httpPresets
                    )

                    Divider()

                    ModelSelectorRow(
                        title: "Realtime 流式模型",
                        subtitle: "用于 GET /v1/realtime WebSocket 会话",
                        selectedModel: $coordinator.settings.realtimeModel,
                        presets: Self.realtimePresets
                    )

                    Divider()

                    SettingsRow(
                        title: "Realtime 失败时自动回退 HTTP",
                        subtitle: "WebSocket 连接异常或返回空文本时使用本地 WAV 重传"
                    ) {
                        Toggle("", isOn: $coordinator.settings.realtimeFallbackToHTTP)
                            .labelsHidden()
                    }

                    Divider()

                    SettingsRow(
                        title: "默认识别语言",
                        subtitle: "自动识别适合中英混说；固定语种可略微提升专有词准确率"
                    ) {
                        Picker("默认语言", selection: $coordinator.settings.language) {
                            ForEach(SpeechLanguage.allCases) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                    }
                }
            }
            .padding(24)
        }
    }
}

// MARK: - 3. Vocabulary & AI Rewrite

private struct VocabularyAndLLMTab: View {
    @Bindable var coordinator: AppCoordinator

    @State private var newTerm: String = ""
    @State private var showBatchSheet: Bool = false
    @State private var batchInput: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                tabHeader(
                    title: "词库与 AI 润色",
                    subtitle: "注入高频专有名词提升识别准确率，并配置可选外部 LLM 二次排版"
                )

                SettingsSectionCard(title: "自定义词库与提示词") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            TextField("输入专有名词或人名，例如 voice-gateway", text: $newTerm)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { addSingleTerm() }

                            Button("添加") {
                                addSingleTerm()
                            }
                            .buttonStyle(.bordered)
                            .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            Button("批量添加") {
                                showBatchSheet.toggle()
                            }
                            .buttonStyle(.bordered)
                        }

                        if showBatchSheet {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("每行一个词，或使用逗号 / 顿号分隔：")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                TextEditor(text: $batchInput)
                                    .font(.system(size: 12.5))
                                    .frame(height: 76)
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
                                    Spacer()
                                    Button("取消") {
                                        showBatchSheet = false
                                        batchInput = ""
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button("导入词条") {
                                        addBatchTerms()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.top, 2)
                        }

                        if coordinator.settings.customVocabulary.isEmpty {
                            Text("暂无词条。添加团队术语、项目代号或常用英文词后，会自动拼接到 STT prompt。")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            ChipFlowLayout(spacing: 6) {
                                ForEach(coordinator.settings.customVocabulary, id: \.self) { term in
                                    HStack(spacing: 5) {
                                        Text(term)
                                            .font(.system(size: 12, weight: .medium))
                                        Button {
                                            coordinator.settings.customVocabulary.removeAll { $0 == term }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 9.5, weight: .bold))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4.5)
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
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("STT 附加提示语（Prompt Suffix）")
                            .font(.system(size: 13, weight: .medium))
                        TextField("例如：使用简体中文标点，保留英文技术术语大小写。", text: $coordinator.settings.sttPromptSuffix)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                SettingsSectionCard(title: "外部 LLM 智能润色（可选）") {
                    SettingsRow(
                        title: "启用 AI 文本润色",
                        subtitle: "转写完成后调用 OpenAI 兼容接口整理标点与口头禅；失败自动保留原文"
                    ) {
                        Toggle("", isOn: $coordinator.settings.enableLLMRewrite)
                            .labelsHidden()
                    }

                    Divider()

                    SettingsRow(
                        title: "LLM Base URL",
                        subtitle: "兼容 OpenAI /v1/chat/completions 格式"
                    ) {
                        TextField("https://api.openai.com/v1", text: $coordinator.settings.llmBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .frame(width: 260)
                    }

                    Divider()

                    SettingsRow(
                        title: "LLM API Key",
                        subtitle: "保存在 macOS 钥匙串"
                    ) {
                        SecureField("sk-...", text: $coordinator.llmAPIKey)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                    }

                    Divider()

                    SettingsRow(
                        title: "LLM 模型名称",
                        subtitle: "推荐使用响应迅速的轻量模型"
                    ) {
                        TextField("gpt-4o-mini", text: $coordinator.settings.llmModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .frame(width: 200)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("润色风格预设")
                                .font(.system(size: 13, weight: .medium))
                            Spacer()
                            Picker("润色预设", selection: $coordinator.settings.llmPreset) {
                                Text("轻度润色").tag(LLMRewritePreset.lightClean)
                                Text("精简书面").tag(LLMRewritePreset.conciseWritten)
                                Text("自定义").tag(LLMRewritePreset.custom)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 240)
                        }

                        if coordinator.settings.llmPreset == .custom {
                            TextEditor(text: $coordinator.settings.llmCustomPrompt)
                                .font(.system(size: 12.5))
                                .frame(height: 82)
                                .padding(4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color(nsColor: .textBackgroundColor))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                                )
                        } else {
                            Text(coordinator.settings.effectiveLLMSystemPrompt)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(VoiceInputTheme.subtleSurface)
                                )
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Button {
                                Task { await coordinator.testLLMConnection() }
                            } label: {
                                HStack(spacing: 6) {
                                    if coordinator.isTestingLLM {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 10.5))
                                    }
                                    Text(coordinator.isTestingLLM ? "测试中…" : "测试润色")
                                        .font(.system(size: 12.5, weight: .medium))
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(coordinator.isTestingLLM)

                            Text("测试句：“嗯那个今天测试一下语音输入系统”")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }

                        if let output = coordinator.llmTestResult {
                            Text(output)
                                .font(.system(size: 12.5))
                                .foregroundStyle(output.hasPrefix("测试失败") ? VoiceInputTheme.danger : .primary)
                                .padding(10)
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
                }
            }
            .padding(24)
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

// MARK: - 4. History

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
            // Top toolbar
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("搜索历史转写…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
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
                .frame(width: 195)

                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Text("清空")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(coordinator.history.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text(coordinator.history.isEmpty ? "暂无听写历史记录" : "没有符合筛选条件的记录")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    if !coordinator.history.isEmpty {
                        Button("重置筛选") {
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
                            HStack(spacing: 6) {
                                Text(entry.createdAt, format: .dateTime.month().day().hour().minute())
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(VoiceInputFormatting.compactSeconds(entry.duration))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }

                            Text(entry.finalText)
                                .font(.system(size: 12.5))
                                .lineLimit(2)

                            HStack(spacing: 5) {
                                historyBadge(entry.mode == .realtimeWS ? "Realtime" : "HTTP")
                                if entry.wasPolished {
                                    historyBadge("已润色", accent: true)
                                }
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(entry.id)
                    }
                    .listStyle(.inset)
                    .frame(minWidth: 230, idealWidth: 255, maxWidth: 290)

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
            Text("此操作会删除本地保存的 \(coordinator.history.count) 条听写记录，且无法撤销。")
        }
    }

    private func historyDetailPane(_ entry: TranscriptEntry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.createdAt, format: .dateTime.year().month().day().hour().minute().second())
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        Text(detailMetadataLine(entry))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    CopyFeedbackButton(textToCopy: entry.finalText, label: "复制结果")

                    Button(role: .destructive) {
                        Task { await coordinator.deleteHistoryEntry(id: entry.id) }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("删除此条记录")
                }

                if entry.wasPolished, let polished = entry.polishedText {
                    comparisonBox(title: "润色后（最终输出）", text: polished, highlight: true)
                    comparisonBox(title: "STT 原始转写", text: entry.rawText, highlight: false)
                } else {
                    comparisonBox(title: "转写文本", text: entry.finalText, highlight: true)
                }
            }
            .padding(18)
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
        if let provider = entry.provider, !provider.isEmpty {
            parts.append(provider)
        }
        switch entry.deliveryOutcome {
        case .pasted:
            parts.append("已自动粘贴")
        case .copiedOnly(let reason):
            parts.append("仅复制（\(reason)）")
        }
        return parts.joined(separator: " · ")
    }

    private func historyBadge(_ text: String, accent: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(accent ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(accent ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05))
            )
    }
}

// MARK: - 5. Permissions & Diagnostics

private struct PermissionsSettingsTab: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .firstTextBaseline) {
                    tabHeader(
                        title: "权限与诊断",
                        subtitle: "检查 macOS 系统授权与全局热键监听引擎状态"
                    )
                    Spacer()
                    Button {
                        Task { await coordinator.refreshPermissions() }
                    } label: {
                        Label("刷新状态", systemImage: "arrow.clockwise")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                VStack(spacing: 10) {
                    permissionCard(
                        kind: .microphone,
                        icon: "mic.fill",
                        description: "采集麦克风音频，生成 16 kHz WAV 与 24 kHz Realtime 流。",
                        granted: coordinator.permissions.microphone,
                        onRequest: { Task { await coordinator.requestMicrophonePermission() } }
                    )

                    permissionCard(
                        kind: .accessibility,
                        icon: "hand.point.up.left.fill",
                        description: "在识别完成后模拟 Cmd+V 自动粘贴到当前光标位置（未开启时降级为仅复制）。",
                        granted: coordinator.permissions.accessibility,
                        onRequest: { Task { await coordinator.requestAccessibilityPermission() } }
                    )

                    permissionCard(
                        kind: .inputMonitoring,
                        icon: "keyboard.badge.ellipsis",
                        description: "全局监听 Fn 按住说话、双击锁定以及 Esc 取消按键。",
                        granted: coordinator.permissions.inputMonitoring,
                        onRequest: { Task { await coordinator.requestInputMonitoringPermission() } }
                    )
                }

                SettingsSectionCard(title: "系统 Fn / Globe 键冲突建议") {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Color.accentColor)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("防止按下 Fn / Globe 键时弹出系统表情符号面板")
                                .font(.system(size: 13, weight: .semibold))
                            (
                                Text("建议前往 macOS「系统设置 → 键盘 → 按下 ")
                                + Text(Image(systemName: "globe"))
                                + Text(" 键时」选择「不执行任何操作」，即可让 VoiceInput 独占 Fn 长按体验。")
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                        }
                    }
                }

                SettingsSectionCard(title: "运行状态诊断") {
                    SettingsRow(
                        title: "全局热键监听引擎",
                        subtitle: coordinator.hotkeyEngineRunning ? "CGEventTap 已激活并正常接收按键" : "未启动（请先授予输入监控权限）"
                    ) {
                        statusPill(
                            text: coordinator.hotkeyEngineRunning ? "运行中" : "未运行",
                            ok: coordinator.hotkeyEngineRunning
                        )
                    }

                    Divider()

                    SettingsRow(
                        title: "可用音频输入设备",
                        subtitle: "当前系统检测到的录音麦克风数量"
                    ) {
                        Text("\(coordinator.availableDevices.count) 个设备")
                            .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                SettingsSectionCard(title: "最近运行日志") {
                    HStack {
                        Text("记录热键触发、录音耗时、网关响应与粘贴结果，便于排查异常")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)

                        Spacer()

                        if !coordinator.diagnosticLogs.isEmpty {
                            CopyFeedbackButton(
                                textToCopy: coordinator.diagnosticLogs.joined(separator: "\n"),
                                compact: false
                            )

                            Button("清空") {
                                coordinator.clearDiagnosticLogs()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    if coordinator.diagnosticLogs.isEmpty {
                        Text("暂无运行日志")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6)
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
                            .padding(8)
                        }
                        .frame(maxHeight: 140)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(nsColor: .textBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
                        )
                    }
                }
            }
            .padding(24)
        }
        .task {
            guard !coordinator.isPreviewMode else { return }
            await coordinator.refreshPermissions()
        }
    }

    private func permissionCard(
        kind: PermissionKind,
        icon: String,
        description: String,
        granted: Bool,
        onRequest: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(granted ? VoiceInputTheme.emerald : VoiceInputTheme.warning)
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill((granted ? VoiceInputTheme.emerald : VoiceInputTheme.warning).opacity(0.12))
                )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(kind.displayName)
                        .font(.system(size: 13.5, weight: .semibold))
                    statusPill(text: granted ? "已授权" : "未授权", ok: granted)
                }
                Text(description)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if !granted {
                    Button("请求授权", action: onRequest)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }

                Button("打开系统设置") {
                    coordinator.openSystemSettings(for: kind)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(VoiceInputTheme.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
        )
    }

    private func statusPill(text: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark" : "exclamationmark")
                .font(.system(size: 9.5, weight: .bold))
            Text(text)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(ok ? VoiceInputTheme.emerald : VoiceInputTheme.warning)
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill((ok ? VoiceInputTheme.emerald : VoiceInputTheme.warning).opacity(0.13))
        )
    }
}

// MARK: - Reusable Components

private func tabHeader(title: String, subtitle: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
        Text(title)
            .font(.system(size: 18, weight: .semibold))
        Text(subtitle)
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
    }
}

private struct SettingsSectionCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(VoiceInputTheme.subtleSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
            )
        }
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 10)
            control
        }
    }
}

/// BenjaminUIX-inspired Gateway test button morphing from Spinner into emerald `✓ 已连通` pill.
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
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                Capsule(style: .continuous)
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
    let subtitle: String
    @Binding var selectedModel: String
    let presets: [String]

    private var isCustom: Bool {
        !presets.contains(selectedModel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsRow(title: title, subtitle: subtitle) {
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
                HStack {
                    Text("自定义模型 ID：")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("输入模型名称", text: $selectedModel)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                }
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
                Text(isRecording ? "请按下组合键…" : shortcut.displayLabel)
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
        let maxWidth = proposal.width ?? 480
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

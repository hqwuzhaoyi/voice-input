import SwiftUI
import UIKit

struct IOSSettingsView: View {
    @Bindable var coordinator: IOSVoiceCoordinator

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
        NavigationStack {
            Form {
                Section("voice-gateway") {
                    LabeledContent("服务地址") {
                        TextField("http://127.0.0.1:8091", text: $coordinator.settings.gatewayBaseURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 14, design: .monospaced))
                    }

                    LabeledContent("API Key") {
                        SecureField("可选 · 钥匙串", text: $coordinator.gatewayAPIKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }

                    Button {
                        Task { await coordinator.testGatewayConnection() }
                    } label: {
                        HStack {
                            Text("测试连接")
                            Spacer()
                            gatewayTestTrailingView
                        }
                    }

                    if let health = coordinator.gatewayHealth, !health.reachable {
                        Text(health.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(VoiceInputTheme.danger)
                    }
                }

                Section("识别") {
                    Picker("模式", selection: $coordinator.settings.transcriptionMode) {
                        Text("HTTP").tag(TranscriptionMode.batchHTTP)
                        Text("Realtime").tag(TranscriptionMode.realtimeWS)
                    }

                    Picker("语言", selection: $coordinator.settings.language) {
                        ForEach(SpeechLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }

                    IOSModelSelectorRow(
                        title: "HTTP 模型",
                        selectedModel: $coordinator.settings.sttModel,
                        presets: Self.httpPresets
                    )

                    IOSModelSelectorRow(
                        title: "Realtime 模型",
                        selectedModel: $coordinator.settings.realtimeModel,
                        presets: Self.realtimePresets
                    )

                    if coordinator.settings.transcriptionMode == .realtimeWS {
                        Toggle("失败时回退 HTTP", isOn: $coordinator.settings.realtimeFallbackToHTTP)
                    }
                }

                Section("词库与润色") {
                    NavigationLink("自定义词库") {
                        IOSVocabularySettingsView(coordinator: coordinator)
                    }

                    NavigationLink {
                        IOSLLMSettingsView(coordinator: coordinator)
                    } label: {
                        HStack {
                            Text("AI 润色")
                            Spacer()
                            Text(coordinator.settings.enableLLMRewrite ? "开启" : "关闭")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    HStack {
                        Text("麦克风")
                        Spacer()
                        if coordinator.isMicrophoneAuthorized {
                            Label("已授权", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(VoiceInputTheme.emerald)
                        } else {
                            Button("请求授权") {
                                Task { await coordinator.requestMicrophonePermission() }
                            }
                            .font(.system(size: 13, weight: .semibold))
                        }
                    }

                    Toggle(
                        "后台语音会话",
                        isOn: Binding(
                            get: { coordinator.isBackgroundSessionActive },
                            set: { enabled in
                                Task { await coordinator.setBackgroundSessionEnabled(enabled) }
                            }
                        )
                    )

                    Toggle("键盘插入后自动回车", isOn: $coordinator.settings.autoReturnAfterInsert)

                    Button("打开系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                } header: {
                    Text("系统与键盘")
                } footer: {
                    Text("添加键盘路径：设置 → 通用 → 键盘 → 添加新键盘 → VoiceInput（开启完全访问）；可将「开始语音听写」绑至操作按钮。")
                }
            }
            .navigationTitle("设置")
        }
    }

    @ViewBuilder
    private var gatewayTestTrailingView: some View {
        if coordinator.isTestingGateway {
            ProgressView()
                .controlSize(.small)
        } else if let health = coordinator.gatewayHealth {
            if health.reachable {
                Label("\(health.latencyMs)ms", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(VoiceInputTheme.emerald)
            } else {
                Label("失败", systemImage: "xmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VoiceInputTheme.danger)
            }
        }
    }
}

private struct IOSModelSelectorRow: View {
    let title: String
    @Binding var selectedModel: String
    let presets: [String]

    private var isCustom: Bool {
        !presets.contains(selectedModel)
    }

    var body: some View {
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

        if isCustom {
            LabeledContent("模型 ID") {
                TextField("输入模型名称", text: $selectedModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .font(.system(size: 14, design: .monospaced))
            }
        }
    }
}

private struct IOSVocabularySettingsView: View {
    @Bindable var coordinator: IOSVoiceCoordinator
    @State private var newTerm = ""

    var body: some View {
        Form {
            Section("添加词条") {
                HStack {
                    TextField("输入专有名词", text: $newTerm)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { addTerm() }

                    Button("添加") { addTerm() }
                        .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            if !coordinator.settings.customVocabulary.isEmpty {
                Section("词库（\(coordinator.settings.customVocabulary.count)）") {
                    ForEach(coordinator.settings.customVocabulary, id: \.self) { term in
                        Text(term)
                    }
                    .onDelete { offsets in
                        coordinator.settings.customVocabulary.remove(atOffsets: offsets)
                    }
                }
            }

            Section("附加提示") {
                TextField("可选 · 如保留英文术语大小写", text: $coordinator.settings.sttPromptSuffix)
            }
        }
        .navigationTitle("词库")
    }

    private func addTerm() {
        let cleaned = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if !coordinator.settings.customVocabulary.contains(cleaned) {
            coordinator.settings.customVocabulary.append(cleaned)
        }
        newTerm = ""
    }
}

private struct IOSLLMSettingsView: View {
    @Bindable var coordinator: IOSVoiceCoordinator

    var body: some View {
        Form {
            Section {
                Toggle("启用 AI 润色", isOn: $coordinator.settings.enableLLMRewrite)
            }

            if coordinator.settings.enableLLMRewrite {
                Section("接口与风格") {
                    LabeledContent("Base URL") {
                        TextField("https://api.openai.com/v1", text: $coordinator.settings.llmBaseURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 14, design: .monospaced))
                    }

                    LabeledContent("API Key") {
                        SecureField("sk-... · 钥匙串", text: $coordinator.llmAPIKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }

                    LabeledContent("模型") {
                        TextField("gpt-4o-mini", text: $coordinator.settings.llmModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 14, design: .monospaced))
                    }

                    Picker("风格", selection: $coordinator.settings.llmPreset) {
                        Text("轻度").tag(LLMRewritePreset.lightClean)
                        Text("书面").tag(LLMRewritePreset.conciseWritten)
                        Text("自定义").tag(LLMRewritePreset.custom)
                    }

                    if coordinator.settings.llmPreset == .custom {
                        TextEditor(text: $coordinator.settings.llmCustomPrompt)
                            .frame(minHeight: 96)
                    }
                }

                Section {
                    Button {
                        Task { await coordinator.testLLMConnection() }
                    } label: {
                        HStack {
                            Text("测试润色")
                            Spacer()
                            if coordinator.isTestingLLM {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(coordinator.isTestingLLM)

                    if let result = coordinator.llmTestResult {
                        Text(result)
                            .font(.system(size: 13))
                            .foregroundStyle(result.hasPrefix("测试失败") ? VoiceInputTheme.danger : .primary)
                    }
                }
            }
        }
        .navigationTitle("AI 润色")
    }
}

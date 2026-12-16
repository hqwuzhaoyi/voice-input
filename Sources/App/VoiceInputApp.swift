import AppKit
import SwiftUI

@main
struct VoiceInputApp: App {
    @NSApplicationDelegateAdaptor(VoiceInputAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(coordinator: appDelegate.coordinator)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: menuBarSymbolName)
                    .symbolRenderingMode(.hierarchical)
                if appDelegate.coordinator.settings.airbandShowMenuBarBadge,
                   let badge = appDelegate.coordinator.airband.menuBarBadgeText {
                    Text(badge)
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }
        }
        .menuBarExtraStyle(.window)

        Window("VoiceInput 设置", id: "settings") {
            SettingsWindowView(coordinator: appDelegate.coordinator)
        }
        .defaultSize(width: 680, height: 500)
        .windowResizability(.contentSize)
    }

    private var menuBarSymbolName: String {
        switch appDelegate.coordinator.hudState {
        case .starting, .recording:
            return "waveform.circle.fill"
        case .transcribing, .polishing:
            return "ellipsis.circle"
        default:
            if case .activeLowOrDegraded(let rate) = appDelegate.coordinator.airband.state,
               rate > 0, rate <= 16_000 {
                return "waveform.badge.exclamationmark"
            }
            return "waveform"
        }
    }
}

@MainActor
final class VoiceInputAppDelegate: NSObject, NSApplicationDelegate {
    let coordinator: AppCoordinator
    let hudController: FloatingHUDController
    private var previewWindow: NSWindow?

    override init() {
        let isXCTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let coordinator = isXCTest ? AppCoordinator.makeTestHost() : AppCoordinator.makeLive()
        self.coordinator = coordinator
        self.hudController = FloatingHUDController(coordinator: coordinator)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Avoid triggering TCC permission dialogs or background taps when hosted by XCTest.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return
        }

        if let previewMode = ProcessInfo.processInfo.environment["VOICEINPUT_PREVIEW_MODE"],
           !previewMode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            applyPreviewMode(previewMode, coordinator: coordinator, hudController: hudController)
            return
        }

        terminateDuplicateInstances()

        hudController.start()
        Task { @MainActor [weak self] in
            await self?.coordinator.start(probeGateway: true)
        }
    }

    private func terminateDuplicateInstances() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.shawn.voiceinput"
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID }

        guard !others.isEmpty else { return }
        for app in others {
            app.terminate()
        }

        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline && others.contains(where: { !$0.isTerminated }) {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }

        for app in others where !app.isTerminated {
            app.forceTerminate()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              !coordinator.isPreviewMode else {
            return
        }
        Task { @MainActor [weak self] in
            await self?.coordinator.refreshPermissions()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              !coordinator.isPreviewMode else {
            return
        }
        coordinator.shutdownForTermination()
    }

    // MARK: - Deterministic Visual Verification Previews

    private func applyPreviewMode(
        _ mode: String,
        coordinator: AppCoordinator,
        hudController: FloatingHUDController
    ) {
        coordinator.isPreviewMode = true
        seedPreviewFixtures(on: coordinator)

        switch mode {
        case "hud_recording":
            coordinator.settings.transcriptionMode = .batchHTTP
            coordinator.audioLevels = [0.22, 0.48, 0.76, 0.92, 0.65, 0.84, 0.54, 0.31, 0.18]
            coordinator.recordingDuration = 4.2
            coordinator.hudState = .recording(
                locked: true,
                startedAt: Date().addingTimeInterval(-4.2),
                liveTranscript: ""
            )
            hudController.start()

        case "hud_realtime":
            coordinator.settings.transcriptionMode = .realtimeWS
            coordinator.audioLevels = [0.30, 0.62, 0.85, 0.71, 0.94, 0.58, 0.77, 0.42, 0.25]
            coordinator.recordingDuration = 6.4
            coordinator.hudState = .recording(
                locked: false,
                startedAt: Date().addingTimeInterval(-6.4),
                liveTranscript: "今天我们把 voice-gateway 的实时流式语音识别接入 macOS 原生客户端，延迟控制得非常理想。"
            )
            hudController.start()

        case "hud_transcribing":
            coordinator.hudState = .transcribing
            hudController.start()

        case "hud_polishing":
            coordinator.hudState = .polishing
            hudController.start()

        case "hud_success":
            coordinator.hudState = .success(
                result: .pasted,
                preview: "今天把 voice-gateway 的实时转写和自动粘贴链路全部打通。"
            )
            hudController.start()

        case "hud_error":
            coordinator.hudState = .error(
                message: "网络连接失败：无法连接 http://127.0.0.1:8091",
                canRetry: true
            )
            hudController.start()

        case "settings":
            if let tabEnv = ProcessInfo.processInfo.environment["VOICEINPUT_PREVIEW_TAB"],
               let tab = SettingsTab(rawValue: tabEnv) {
                coordinator.selectedSettingsTab = tab
            }
            let view = SettingsWindowView(coordinator: coordinator)
            presentPreviewWindow(
                title: "VoiceInput 设置",
                size: NSSize(width: 680, height: 500),
                rootView: view
            )

        case "popover":
            let view = MenuBarPopoverView(coordinator: coordinator)
            presentPreviewWindow(
                title: "VoiceInput",
                size: NSSize(width: 308, height: 420),
                rootView: view
            )

        default:
            hudController.start()
        }
    }

    private func presentPreviewWindow<Content: View>(
        title: String,
        size: NSSize,
        rootView: Content
    ) {
        NSApp.setActivationPolicy(.regular)
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.contentView = hosting
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.previewWindow = window
    }

    private func seedPreviewFixtures(on coordinator: AppCoordinator) {
        coordinator.permissions = PermissionSnapshot(
            microphone: true,
            accessibility: true,
            inputMonitoring: true
        )
        coordinator.hotkeyEngineRunning = true
        coordinator.gatewayHealth = GatewayHealthResult(
            reachable: true,
            statusCode: 200,
            detail: "ok (HTTP 200)",
            latencyMs: 18
        )
        coordinator.availableDevices = [
            AudioDeviceInfo(uid: "builtin-mic", name: "MacBook Pro 麦克风", isDefault: true),
            AudioDeviceInfo(uid: "airpods-pro", name: "AirPods Pro", isDefault: false)
        ]
        let previewAirPods = BluetoothHeadsetDevice(
            outputDeviceID: 201,
            inputDeviceID: 202,
            name: "Shawn’s AirPods Pro 3",
            outputUID: "AA-BB-CC-DD:output",
            modelUID: "2027 4c",
            transportType: 0x626C_7565, // 'blue'
            stereoHFPSupported: true,
            stereoHFPAllowed: true,
            stereoHFPEnabled: true,
            formatSettable: true,
            currentProfileRaw: BluetoothAudioProfile.sco.rawValue,
            nominalSampleRate: 48_000,
            isOutputRunning: false,
            isInputRunning: true,
            isDefaultOutput: true
        )
        coordinator.settings.airbandEnabled = true
        coordinator.airband.seedPreview(
            headsets: [previewAirPods],
            selectedHeadset: previewAirPods,
            state: .activeHighStereo,
            isEnabled: true,
            isKeeperHolding: true,
            eventLogs: [
                "[17:30:01.120] Engaging High Stereo HFP on Shawn’s AirPods Pro 3 (output=201, input=202)",
                "[17:30:01.210] StereoHFP: set btfo=1 on device 201",
                "[17:30:01.390] InputKeeper: holding input device 202 with zero-stream IOProc"
            ]
        )
        coordinator.history = [
            TranscriptEntry(
                createdAt: Date().addingTimeInterval(-120),
                rawText: "嗯今天把 voice-gateway 的实时流式识别接入 macOS 客户端吧",
                polishedText: "今天把 voice-gateway 的实时流式识别接入 macOS 客户端。",
                finalText: "今天把 voice-gateway 的实时流式识别接入 macOS 客户端。",
                duration: 3.4,
                provider: "realtime",
                sttModel: "gpt-realtime-2.1-mini",
                mode: .realtimeWS,
                wasPolished: true,
                deliveryOutcome: .pasted
            ),
            TranscriptEntry(
                createdAt: Date().addingTimeInterval(-480),
                rawText: "确认一下 Swift 6 并发检查没有警告就可以提交",
                finalText: "确认一下 Swift 6 并发检查没有警告就可以提交",
                duration: 2.1,
                provider: "gemini:primary",
                sttModel: "whisper-1",
                mode: .batchHTTP,
                wasPolished: false,
                deliveryOutcome: .pasted
            ),
            TranscriptEntry(
                createdAt: Date().addingTimeInterval(-1200),
                rawText: "Tailscale 地址是 100.64.0.1 端口 8091",
                finalText: "Tailscale 地址是 100.64.0.1 端口 8091",
                duration: 2.8,
                provider: "openai:default",
                sttModel: "gpt-transcribe",
                mode: .batchHTTP,
                wasPolished: false,
                deliveryOutcome: .copiedOnly(reason: "当前为密码输入框，已复制到剪贴板")
            )
        ]
    }
}

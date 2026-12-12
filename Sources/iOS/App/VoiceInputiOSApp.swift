import SwiftUI

@main
struct VoiceInputiOSApp: App {
    @State private var coordinator = IOSVoiceCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TabView(selection: $coordinator.selectedTab) {
                IOSDictationView(coordinator: coordinator)
                    .tabItem {
                        Label("听写", systemImage: "waveform")
                    }
                    .tag(IOSVoiceCoordinator.AppTab.dictation)

                IOSHistoryView(coordinator: coordinator)
                    .tabItem {
                        Label("历史", systemImage: "clock")
                    }
                    .tag(IOSVoiceCoordinator.AppTab.history)

                IOSSettingsView(coordinator: coordinator)
                    .tabItem {
                        Label("设置", systemImage: "slider.horizontal.3")
                    }
                    .tag(IOSVoiceCoordinator.AppTab.settings)
            }
            .tint(.primary)
            .task {
                let args = ProcessInfo.processInfo.arguments
                if args.contains("--tab=settings") {
                    coordinator.selectedTab = .settings
                } else if args.contains("--tab=history") {
                    coordinator.selectedTab = .history
                }
                if let gatewayArg = args.first(where: { $0.hasPrefix("--gateway=") }) {
                    let value = String(gatewayArg.dropFirst("--gateway=".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty {
                        coordinator.settings.gatewayBaseURL = value
                    }
                }
                if let modeArg = args.first(where: { $0.hasPrefix("--mode=") }) {
                    let rawMode = String(modeArg.dropFirst("--mode=".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let mode = TranscriptionMode(rawValue: rawMode) {
                        coordinator.settings.transcriptionMode = mode
                    }
                }
                let envKey = ProcessInfo.processInfo.environment["VOICEINPUT_GATEWAY_KEY"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let argKey = args.first(where: { $0.hasPrefix("--gateway-key=") }).map {
                    String($0.dropFirst("--gateway-key=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let key = [argKey, envKey].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                    coordinator.gatewayAPIKey = key
                }
                await coordinator.start(probeGateway: true)
            }
            .onOpenURL { url in
                Task { await coordinator.handleIncomingURL(url) }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { await coordinator.refreshStatus() }
                } else if newPhase == .background {
                    coordinator.sessionActivatedFromKeyboard = false
                }
            }
        }
    }
}

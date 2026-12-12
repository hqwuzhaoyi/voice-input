import OSLog
import SwiftUI
import UIKit

@MainActor
final class VoiceInputKeyboardViewController: UIInputViewController {
    private static let logger = Logger(subsystem: "com.shawn.voiceinput.ios.keyboard", category: "keyboard")
    private static weak var activeController: VoiceInputKeyboardViewController?

    private let stateModel = KeyboardExtensionState()
    private var darwinObserver: DarwinNotificationObserver?
    private var hostingController: UIHostingController<KeyboardCanvasView>?
    private var ackWatchdogTask: Task<Void, Never>?
    private var isViewVisible = false

    override func viewDidLoad() {
        super.viewDidLoad()

        stateModel.hasFullAccess = hasFullAccess
        stateModel.refreshSettings()
        stateModel.refreshSnapshotOnly()

        let root = KeyboardCanvasView(
            state: stateModel,
            onPrimaryOrbTap: { [weak self] in
                self?.handlePrimaryOrbTap()
            },
            onActivateSession: { [weak self] in
                self?.handleActivateSession()
            },
            onCancelRecording: { [weak self] in
                self?.handleCancelRecording()
            },
            onDismissError: { [weak self] in
                self?.stateModel.dismissError()
            },
            onOpenSettings: { [weak self] in
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    self?.openHostURL(url)
                }
            },
            onNextKeyboard: { [weak self] in
                self?.advanceToNextInputMode()
            },
            onReturn: { [weak self] in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self?.textDocumentProxy.insertText("\n")
            },
            onDeleteBackward: { [weak self] in
                self?.textDocumentProxy.deleteBackward()
            }
        )

        let hosting = UIHostingController(rootView: root)
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(hosting)
        view.addSubview(hosting.view)
        let heightConstraint = hosting.view.heightAnchor.constraint(equalToConstant: 188)
        heightConstraint.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            heightConstraint
        ])
        hosting.didMove(toParent: self)
        self.hostingController = hosting
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isViewVisible = true
        Self.activeController = self
        setupDarwinObservers()
        stateModel.hasFullAccess = hasFullAccess
        stateModel.needsSwitchKey = needsInputModeSwitchKey
        stateModel.refreshSettings()
        stateModel.refreshSnapshotOnly()
        consumeAndInsertPendingText()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isViewVisible = true
        Self.activeController = self
        setupDarwinObservers()
        stateModel.hasFullAccess = hasFullAccess
        stateModel.needsSwitchKey = needsInputModeSwitchKey
        stateModel.refreshSettings()
        stateModel.refreshSnapshotOnly()
        consumeAndInsertPendingText()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isViewVisible = false
        ackWatchdogTask?.cancel()
        ackWatchdogTask = nil
        darwinObserver = nil
        if Self.activeController === self {
            Self.activeController = nil
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isViewVisible = false
        ackWatchdogTask?.cancel()
        ackWatchdogTask = nil
        darwinObserver = nil
        if Self.activeController === self {
            Self.activeController = nil
        }
    }

    private func setupDarwinObservers() {
        guard darwinObserver == nil else { return }
        darwinObserver = DarwinNotificationObserver(registrations: [
            (SharedDictationIPC.Event.stateChanged, { @MainActor @Sendable [weak self] in
                guard let self else { return }
                let previousPhase = self.stateModel.snapshot.phase
                self.stateModel.refreshSnapshotOnly()
                let phase = self.stateModel.snapshot.phase

                if phase == .starting {
                    self.scheduleHostStartCompletionWatchdog(baselineUpdatedAt: self.stateModel.snapshot.updatedAt)
                } else {
                    self.ackWatchdogTask?.cancel()
                    self.ackWatchdogTask = nil
                }

                if previousPhase == .recording && phase != .recording {
                    self.stateModel.refreshSettings()
                }
                if self.stateModel.snapshot.pendingInsertText != nil {
                    self.consumeAndInsertPendingText()
                }
            }),
            (SharedDictationIPC.Event.transcriptReady, { @MainActor @Sendable [weak self] in
                guard let self else { return }
                self.ackWatchdogTask?.cancel()
                self.ackWatchdogTask = nil
                self.consumeAndInsertPendingText()
                self.stateModel.refreshSnapshotOnly()
            })
        ])
    }

    private func handleActivateSession() {
        guard hasFullAccess else {
            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                openHostURL(settingsURL)
            }
            return
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if let sessionURL = URL(string: "voiceinput://session") {
            openHostURL(sessionURL)
        }
    }

    private func handleCancelRecording() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        ackWatchdogTask?.cancel()
        ackWatchdogTask = nil
        stateModel.clearOptimisticStarting()
        SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Command.cancelRecord)
    }

    private func handlePrimaryOrbTap() {
        guard hasFullAccess else {
            if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                openHostURL(settingsURL)
            }
            return
        }

        stateModel.refreshSnapshotOnly()
        let snapshot = stateModel.snapshot

        if stateModel.isOptimisticStarting || snapshot.phase == .starting {
            handleCancelRecording()
            return
        }

        if snapshot.phase == .recording {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Command.stopRecord)
            return
        }

        if snapshot.sessionActive {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            stateModel.clearInsertedFeedback()
            stateModel.dismissError()
            stateModel.beginOptimisticStarting()
            let baselineUpdatedAt = snapshot.updatedAt
            SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Command.startRecord)
            scheduleHostACKWatchdog(baselineUpdatedAt: baselineUpdatedAt)
        } else if let sessionURL = URL(string: "voiceinput://session") {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            openHostURL(sessionURL)
        }
    }

    private func scheduleHostACKWatchdog(baselineUpdatedAt: Date) {
        ackWatchdogTask?.cancel()
        ackWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.isViewVisible else { return }
            self.stateModel.refreshSnapshotOnly()
            let current = self.stateModel.snapshot
            guard current.phase != .starting,
                  current.phase != .recording,
                  current.phase != .processing,
                  current.phase != .error,
                  current.updatedAt == baselineUpdatedAt
            else {
                return
            }

            // Host app was likely suspended or terminated by iOS; reset stale flag and surface error clearly.
            self.stateModel.clearOptimisticStarting()
            var cleared = current
            cleared.sessionActive = false
            cleared.phase = .idle
            cleared.updatedAt = Date()
            SharedDictationIPC.saveSnapshot(cleared)
            self.stateModel.refreshSnapshotOnly()
            self.stateModel.showError("后台会话已暂停，请轻点下方重新激活")
        }
    }

    private func scheduleHostStartCompletionWatchdog(baselineUpdatedAt: Date) {
        ackWatchdogTask?.cancel()
        ackWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self, self.isViewVisible else { return }
            self.stateModel.refreshSnapshotOnly()
            let current = self.stateModel.snapshot
            guard current.phase == .starting, current.updatedAt == baselineUpdatedAt else { return }

            self.stateModel.clearOptimisticStarting()
            var reset = current
            reset.phase = .idle
            reset.updatedAt = Date()
            SharedDictationIPC.saveSnapshot(reset)
            self.stateModel.refreshSnapshotOnly()
            self.stateModel.showError("麦克风启动超时，请重试")
        }
    }

    private func consumeAndInsertPendingText() {
        guard isViewVisible, Self.activeController === self, hasFullAccess else { return }
        guard let text = SharedDictationIPC.consumePendingInsertText() else { return }
        let autoReturn = stateModel.autoReturnAfterInsert
        let cleaned = text.hasSuffix("\n") ? String(text.dropLast()) : text
        Self.logger.notice("Inserting transcript len=\(cleaned.count) autoReturn=\(autoReturn)")
        if !cleaned.isEmpty {
            textDocumentProxy.insertText(cleaned)
        }
        if autoReturn {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(35))
                self?.textDocumentProxy.insertText("\n")
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        stateModel.flashInsertedFeedback()
        stateModel.refreshSnapshotOnly()
    }

    private func openHostURL(_ url: URL) {
        Self.logger.notice("Opening host URL from keyboard extension")
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }
}

enum KeyboardDisplayState: Equatable {
    case needsFullAccess
    case sessionInactive
    case idle
    case starting
    case recording
    case processing(isPolishing: Bool)
    case success
    case error(message: String)
}

@MainActor
@Observable
private final class KeyboardExtensionState {
    var hasFullAccess: Bool = false
    var needsSwitchKey: Bool = true
    var snapshot: DictationIPCSnapshot = .idle
    var mode: TranscriptionMode = .realtimeWS
    var autoReturnAfterInsert: Bool = true
    var justInserted: Bool = false
    var isOptimisticStarting: Bool = false
    var errorBannerMessage: String?

    @ObservationIgnored private var resetFeedbackTask: Task<Void, Never>?
    @ObservationIgnored private var errorDismissTask: Task<Void, Never>?
    @ObservationIgnored private var lastDismissedErrorAt: Date?

    var displayState: KeyboardDisplayState {
        if !hasFullAccess {
            return .needsFullAccess
        }
        if justInserted {
            return .success
        }
        if isOptimisticStarting || snapshot.phase == .starting {
            return .starting
        }
        switch snapshot.phase {
        case .recording:
            return .recording
        case .processing:
            return .processing(isPolishing: snapshot.isPolishing)
        case .error:
            if let msg = errorBannerMessage, !msg.isEmpty {
                return .error(message: msg)
            }
            return snapshot.sessionActive ? .idle : .sessionInactive
        case .idle, .ready:
            if let msg = errorBannerMessage, !msg.isEmpty {
                return .error(message: msg)
            }
            return snapshot.sessionActive ? .idle : .sessionInactive
        case .starting:
            return .starting
        }
    }

    func refreshSettings() {
        let settings = SettingsStore(userDefaults: SharedAppGroup.userDefaults).load()
        mode = settings.transcriptionMode
        autoReturnAfterInsert = settings.autoReturnAfterInsert
    }

    func refreshSnapshotOnly() {
        let loaded = SharedDictationIPC.loadSnapshot()
        snapshot = loaded

        switch loaded.phase {
        case .starting, .recording, .processing, .error:
            isOptimisticStarting = false
            if loaded.phase == .recording || loaded.phase == .processing {
                errorDismissTask?.cancel()
                errorDismissTask = nil
                errorBannerMessage = nil
            }
        case .ready:
            errorDismissTask?.cancel()
            errorDismissTask = nil
            errorBannerMessage = nil
        case .idle:
            break
        }

        if loaded.phase == .error,
           let message = loaded.lastError?.trimmingCharacters(in: .whitespacesAndNewlines),
           !message.isEmpty,
           loaded.updatedAt != lastDismissedErrorAt {
            showError(message)
        }
    }

    func beginOptimisticStarting() {
        isOptimisticStarting = true
    }

    func clearOptimisticStarting() {
        isOptimisticStarting = false
    }

    func showError(_ message: String) {
        errorBannerMessage = message
        errorDismissTask?.cancel()
        errorDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.dismissError()
        }
    }

    func dismissError() {
        errorDismissTask?.cancel()
        errorDismissTask = nil
        if snapshot.phase == .error {
            lastDismissedErrorAt = snapshot.updatedAt
        }
        errorBannerMessage = nil
    }

    func clearInsertedFeedback() {
        resetFeedbackTask?.cancel()
        resetFeedbackTask = nil
        justInserted = false
    }

    func flashInsertedFeedback() {
        justInserted = true
        resetFeedbackTask?.cancel()
        resetFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled, let self else { return }
            withAnimation(EmilMotion.ease) {
                self.justInserted = false
            }
        }
    }
}

private struct KeyboardCanvasView: View {
    let state: KeyboardExtensionState
    let onPrimaryOrbTap: () -> Void
    let onActivateSession: () -> Void
    let onCancelRecording: () -> Void
    let onDismissError: () -> Void
    let onOpenSettings: () -> Void
    let onNextKeyboard: () -> Void
    let onReturn: () -> Void
    let onDeleteBackward: () -> Void

    @State private var isDeleting = false
    @State private var repeatDeleteTask: Task<Void, Never>?

    private var displayState: KeyboardDisplayState {
        state.displayState
    }

    private var isStartingOrRecording: Bool {
        switch displayState {
        case .starting, .recording:
            return true
        default:
            return false
        }
    }

    private var isBusyPhase: Bool {
        switch displayState {
        case .processing, .success:
            return true
        default:
            return false
        }
    }

    private var orbMode: EmilOrbMode {
        switch displayState {
        case .needsFullAccess, .sessionInactive:
            return .sessionInactive
        case .idle, .error:
            return .idle
        case .starting:
            return .starting
        case .recording:
            return .recording
        case .processing(let isPolishing):
            return .processing(isPolishing: isPolishing)
        case .success:
            return .success
        }
    }

    private var hudContent: IOSKeyboardHUDContent {
        switch displayState {
        case .needsFullAccess, .sessionInactive:
            return .sessionInactive(onActivate: onActivateSession)
        case .idle:
            return .idle(autoReturn: state.autoReturnAfterInsert)
        case .starting:
            return .starting
        case .recording:
            return .recording(
                levels: state.snapshot.audioLevels,
                duration: state.snapshot.duration,
                isRealtimeMode: state.mode == .realtimeWS,
                isRealtimeConnected: state.snapshot.isRealtimeConnected,
                liveTranscript: state.snapshot.liveTranscript
            )
        case .processing(let isPolishing):
            return .processing(isPolishing: isPolishing)
        case .success:
            return .success(autoReturned: state.autoReturnAfterInsert)
        case .error(let message):
            return .error(message: message, onDismiss: onDismissError)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !state.hasFullAccess {
                Spacer(minLength: 0)
                fullAccessButton
                    .padding(.horizontal, 16)
                Spacer(minLength: 0)
            } else {
                IOSKeyboardHUDStrip(content: hudContent)
                    .padding(.top, 8)
                    .padding(.horizontal, 14)

                persistentOrbRow
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 6)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if state.hasFullAccess, state.needsSwitchKey {
                Button(action: onNextKeyboard) {
                    Image(systemName: "globe")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 8)
                .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear {
            repeatDeleteTask?.cancel()
            repeatDeleteTask = nil
        }
    }

    private var fullAccessButton: some View {
        Button(action: onOpenSettings) {
            HStack(spacing: 8) {
                Image(systemName: "lock.open")
                Text("开启完全访问以使用语音")
                    .font(.system(size: 14, weight: .medium))
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, maxHeight: 76)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(VoiceInputTheme.subtleSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(VoiceInputTheme.hairlineBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var persistentOrbRow: some View {
        HStack(spacing: 42) {
            leftContextualButton
            centerLargeOrb
            rightContextualButton
        }
    }

    private var leftContextualButton: some View {
        let showCancel = isStartingOrRecording
        let dimmed = isBusyPhase

        return EmilCircularActionButton(
            primarySystemImage: "delete.left",
            secondarySystemImage: "xmark",
            showSecondary: showCancel,
            style: .neutral,
            dimmed: dimmed,
            primaryOffsetX: -1
        )
        .scaleEffect(isDeleting ? 0.92 : 1.0)
        .animation(EmilMotion.pressEase, value: isDeleting)
        .allowsHitTesting(!dimmed)
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !isDeleting, !dimmed else { return }
                    isDeleting = true

                    if showCancel {
                        return
                    }

                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onDeleteBackward()
                    repeatDeleteTask?.cancel()
                    repeatDeleteTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(340))
                        while !Task.isCancelled {
                            onDeleteBackward()
                            try? await Task.sleep(for: .milliseconds(75))
                        }
                    }
                }
                .onEnded { _ in
                    let shouldCancelTap = showCancel && isDeleting
                    isDeleting = false
                    repeatDeleteTask?.cancel()
                    repeatDeleteTask = nil
                    if shouldCancelTap {
                        onCancelRecording()
                    }
                }
        )
    }

    private var rightContextualButton: some View {
        let hideReturn = isStartingOrRecording || isBusyPhase

        return Button {
            guard !hideReturn else { return }
            onReturn()
        } label: {
            EmilCircularActionButton(
                primarySystemImage: "return",
                secondarySystemImage: "return",
                showSecondary: false,
                style: .neutral,
                dimmed: false
            )
        }
        .buttonStyle(.plain)
        .opacity(hideReturn ? 0 : 1)
        .scaleEffect(hideReturn ? 0.86 : 1.0)
        .allowsHitTesting(!hideReturn)
        .animation(EmilMotion.ease, value: hideReturn)
    }

    private var centerLargeOrb: some View {
        Button(action: onPrimaryOrbTap) {
            EmilLargeOrbView(
                orbSize: 84,
                mode: orbMode,
                levels: state.snapshot.audioLevels,
                isPressed: false
            )
            .opacity(isBusyPhase ? 0.88 : 1.0)
        }
        .buttonStyle(EmilOrbPressButtonStyle())
        .disabled(isBusyPhase)
    }
}

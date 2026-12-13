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
    private var livenessCheckTask: Task<Void, Never>?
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
            onReturnTap: { [weak self] in
                self?.handleReturnTap()
            },
            onDeleteBackward: { [weak self] in
                self?.handleDeleteBackward()
            },
            onCommitDraft: { [weak self] in
                self?.handleCommitDraft()
            },
            onDiscardDraft: { [weak self] in
                self?.handleDiscardDraft()
            },
            onSelectDraftOffset: { [weak self] offset in
                self?.handleSelectDraftOffset(offset)
            },
            onTrackPointActivate: { [weak self] in
                self?.handleTrackPointActivate()
            },
            onTrackPointStep: { [weak self] dx, dy in
                self?.handleTrackPointStep(dx: dx, dy: dy)
            },
            onToggleQuickSettings: { [weak self] in
                self?.handleToggleQuickSettings()
            },
            onSelectRealtimeMode: { [weak self] isRealtime in
                self?.handleSetTranscriptionMode(isRealtime ? .realtimeWS : .batchHTTP)
            },
            onToggleLLMRewrite: { [weak self] in
                self?.handleToggleLLMRewrite()
            },
            onOpenAppSettings: { [weak self] in
                self?.handleOpenAppSettings()
            }
        )

        let hosting = UIHostingController(rootView: root)
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(hosting)
        view.addSubview(hosting.view)
        let heightConstraint = hosting.view.heightAnchor.constraint(equalToConstant: 196)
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
        verifyHostLivenessIfNeeded()
        consumePendingTranscriptToDraft()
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
        verifyHostLivenessIfNeeded()
        consumePendingTranscriptToDraft()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isViewVisible = false
        livenessCheckTask?.cancel()
        livenessCheckTask = nil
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
        livenessCheckTask?.cancel()
        livenessCheckTask = nil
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
                self.livenessCheckTask?.cancel()
                self.livenessCheckTask = nil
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
                    self.consumePendingTranscriptToDraft()
                }
            }),
            (SharedDictationIPC.Event.transcriptReady, { @MainActor @Sendable [weak self] in
                guard let self else { return }
                self.livenessCheckTask?.cancel()
                self.livenessCheckTask = nil
                self.ackWatchdogTask?.cancel()
                self.ackWatchdogTask = nil
                self.consumePendingTranscriptToDraft()
                self.stateModel.refreshSnapshotOnly()
            })
        ])
    }

    private func verifyHostLivenessIfNeeded() {
        livenessCheckTask?.cancel()
        livenessCheckTask = nil

        let snapshot = stateModel.snapshot
        guard hasFullAccess, snapshot.sessionActive, snapshot.phase == .idle else {
            return
        }

        let baselineUpdatedAt = snapshot.updatedAt
        SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Command.ping)

        livenessCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self, self.isViewVisible else { return }
            self.livenessCheckTask = nil

            self.stateModel.refreshSnapshotOnly()
            let current = self.stateModel.snapshot
            guard current.sessionActive,
                  current.phase == .idle,
                  current.updatedAt == baselineUpdatedAt
            else {
                return
            }

            Self.logger.warning("Host ping timed out; clearing stale sessionActive flag")
            var cleared = current
            cleared.sessionActive = false
            cleared.phase = .idle
            cleared.updatedAt = Date()
            SharedDictationIPC.saveSnapshot(cleared)
            self.stateModel.refreshSnapshotOnly()
        }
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
        stateModel.isQuickSettingsOpen = false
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
            self.stateModel.showError("后台会话已断开，请轻点下方激活语音")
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

    private func consumePendingTranscriptToDraft() {
        guard isViewVisible, Self.activeController === self, hasFullAccess else { return }
        guard let text = SharedDictationIPC.consumePendingInsertText() else { return }
        let cleaned = text.hasSuffix("\n") ? String(text.dropLast()) : text
        Self.logger.notice("Buffering transcript to keyboard draft len=\(cleaned.count)")
        if !cleaned.isEmpty {
            stateModel.draftBuffer.insert(cleaned)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        stateModel.refreshSnapshotOnly()
    }

    private func handleCommitDraft() {
        let committed = stateModel.draftBuffer.takeAllForCommit()
        guard !committed.isEmpty else { return }
        Self.logger.notice("Committing keyboard draft len=\(committed.count)")
        textDocumentProxy.insertText(committed)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        stateModel.flashInsertedFeedback()
    }

    private func handleDiscardDraft() {
        guard !stateModel.draftBuffer.isEmpty else { return }
        stateModel.draftBuffer.clear()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func handleSelectDraftOffset(_ offset: Int) {
        guard !stateModel.draftBuffer.isEmpty else { return }
        stateModel.draftBuffer.setCursor(offset: offset)
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func handleDeleteBackward() {
        stateModel.isQuickSettingsOpen = false
        if !stateModel.draftBuffer.isEmpty {
            stateModel.draftBuffer.deleteBackward()
        } else {
            textDocumentProxy.deleteBackward()
        }
    }

    private func handleReturnTap() {
        stateModel.isQuickSettingsOpen = false
        if !stateModel.draftBuffer.isEmpty {
            handleCommitDraft()
        } else {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            textDocumentProxy.insertText("\n")
        }
    }

    private func handleTrackPointActivate() {
        stateModel.isQuickSettingsOpen = false
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func handleToggleQuickSettings() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        stateModel.isQuickSettingsOpen.toggle()
    }

    private func handleSetTranscriptionMode(_ newMode: TranscriptionMode) {
        let store = SettingsStore(userDefaults: SharedAppGroup.userDefaults)
        var updated = store.load()
        guard updated.transcriptionMode != newMode else { return }
        updated.transcriptionMode = newMode
        store.save(updated)
        stateModel.refreshSettings()
        SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Command.settingsChanged)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func handleToggleLLMRewrite() {
        let store = SettingsStore(userDefaults: SharedAppGroup.userDefaults)
        var updated = store.load()
        updated.enableLLMRewrite.toggle()
        store.save(updated)
        stateModel.refreshSettings()
        SharedDictationIPC.postDarwinNotification(SharedDictationIPC.Command.settingsChanged)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func handleOpenAppSettings() {
        stateModel.isQuickSettingsOpen = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let url = URL(string: "voiceinput://settings") {
            openHostURL(url)
        }
    }

    private func handleTrackPointStep(dx: Int, dy: Int) {
        var moved = false
        if !stateModel.draftBuffer.isEmpty {
            if dy != 0 {
                moved = stateModel.draftBuffer.moveVertical(byLines: dy) || moved
            }
            if dx != 0 {
                moved = stateModel.draftBuffer.moveHorizontal(by: dx) || moved
            }
        } else {
            if dy != 0 {
                let before = textDocumentProxy.documentContextBeforeInput ?? ""
                let after = textDocumentProxy.documentContextAfterInput ?? ""
                let offset = HostCursorNavigator.verticalUTF16Offset(before: before, after: after, moveUp: dy < 0)
                if offset != 0 {
                    textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
                    moved = true
                }
            }
            if dx != 0 {
                let before = textDocumentProxy.documentContextBeforeInput ?? ""
                let after = textDocumentProxy.documentContextAfterInput ?? ""
                let offset = HostCursorNavigator.horizontalUTF16Offset(before: before, after: after, moveLeft: dx < 0)
                if offset != 0 {
                    textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
                    moved = true
                }
            }
        }

        if moved {
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private func openHostURL(_ url: URL) {
        Self.logger.notice("Opening host URL from keyboard extension: \(url.absoluteString)")
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) { success in
                    Self.logger.notice("UIApplication.open completed success=\(success)")
                }
                return
            }
            responder = current.next
        }
        extensionContext?.open(url) { success in
            Self.logger.notice("extensionContext.open completed success=\(success)")
        }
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
    var enableLLMRewrite: Bool = false
    var isQuickSettingsOpen: Bool = false
    var justInserted: Bool = false
    var isOptimisticStarting: Bool = false
    var errorBannerMessage: String?
    var draftBuffer = KeyboardDraftBuffer()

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
        enableLLMRewrite = settings.enableLLMRewrite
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
    let onReturnTap: () -> Void
    let onDeleteBackward: () -> Void
    let onCommitDraft: () -> Void
    let onDiscardDraft: () -> Void
    let onSelectDraftOffset: (_ offset: Int) -> Void
    let onTrackPointActivate: () -> Void
    let onTrackPointStep: (_ dx: Int, _ dy: Int) -> Void
    let onToggleQuickSettings: () -> Void
    let onSelectRealtimeMode: (_ isRealtime: Bool) -> Void
    let onToggleLLMRewrite: () -> Void
    let onOpenAppSettings: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isDeleting = false
    @State private var repeatDeleteTask: Task<Void, Never>?

    @State private var joystickActive = false
    @State private var domeOffset: CGSize = .zero
    @State private var dragTranslation: CGSize = .zero
    @State private var litDirections: (up: Bool, down: Bool, left: Bool, right: Bool) = (false, false, false, false)
    @State private var joystickRepeatTask: Task<Void, Never>?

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

    private var deckStage: KeyboardDeckStage {
        if isStartingOrRecording {
            return .recording
        }
        if !state.draftBuffer.isEmpty && !isBusyPhase {
            return .editing
        }
        return .idle
    }

    private var morphAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : EmilMotion.morphSpring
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
        if state.isQuickSettingsOpen && deckStage != .recording {
            return .quickSettings(
                isRealtimeMode: state.mode == .realtimeWS,
                enableLLMRewrite: state.enableLLMRewrite,
                onSelectRealtimeMode: onSelectRealtimeMode,
                onTogglePolish: onToggleLLMRewrite,
                onOpenHostSettings: onOpenAppSettings
            )
        }
        switch displayState {
        case .needsFullAccess, .sessionInactive:
            return .sessionInactive(onActivate: onActivateSession)
        case .idle:
            if !state.draftBuffer.isEmpty {
                return .draft(
                    buffer: state.draftBuffer,
                    onDiscard: onDiscardDraft,
                    onCommit: onCommitDraft,
                    onSelectOffset: onSelectDraftOffset
                )
            }
            return .idle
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
            return .success
        case .error(let message):
            return .error(message: message, onDismiss: onDismissError)
        }
    }

    var body: some View {
        let isRecStage = deckStage == .recording
        let gearVisible = !isRecStage

        VStack(spacing: 0) {
            if !state.hasFullAccess {
                Spacer(minLength: 0)
                fullAccessButton
                    .padding(.horizontal, 16)
                Spacer(minLength: 0)
            } else {
                HStack(spacing: gearVisible ? 8 : 0) {
                    IOSKeyboardHUDStrip(content: hudContent)
                        .frame(maxWidth: .infinity)

                    KeyboardSettingsGearButton(isActive: state.isQuickSettingsOpen && gearVisible) {
                        onToggleQuickSettings()
                    }
                    .frame(width: gearVisible ? 34 : 0)
                    .opacity(gearVisible ? 1 : 0)
                    .scaleEffect(gearVisible ? 1 : 0.85)
                    .clipped()
                    .allowsHitTesting(gearVisible)
                }
                .frame(height: 54)
                .padding(.top, 6)
                .padding(.horizontal, 14)
                .animation(morphAnimation, value: isRecStage)

                adaptiveDeckStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.leading, state.needsSwitchKey ? 34 : 14)
                    .padding(.trailing, 14)
                    .padding(.bottom, 8)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if state.hasFullAccess, state.needsSwitchKey {
                Button(action: onNextKeyboard) {
                    Image(systemName: "globe")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.leading, 6)
                .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear {
            repeatDeleteTask?.cancel()
            repeatDeleteTask = nil
            joystickRepeatTask?.cancel()
            joystickRepeatTask = nil
            joystickActive = false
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

    private var adaptiveDeckStage: some View {
        GeometryReader { geo in
            let totalW = max(280, geo.size.width)
            let rightW: CGFloat = {
                switch deckStage {
                case .idle: return 62
                case .recording: return 64
                case .editing: return max(110, totalW - 68 - 104 - 20)
                }
            }()
            let tpW: CGFloat = {
                switch deckStage {
                case .idle:
                    return min(92, max(76, ((totalW - 20) * 0.27).rounded()))
                case .recording:
                    return 0
                case .editing:
                    return 104
                }
            }()
            let pcmW: CGFloat = {
                switch deckStage {
                case .idle:
                    return max(150, totalW - rightW - tpW - 20)
                case .recording:
                    return max(200, totalW - rightW - 10)
                case .editing:
                    return 68
                }
            }()
            let isRec = deckStage == .recording

            HStack(spacing: 0) {
                leftRecorderModule
                    .frame(width: pcmW, height: 104)
                    .padding(.trailing, 10)

                centerTrackPointSquareModule
                    .frame(width: tpW, height: 104)
                    .opacity(isRec ? 0 : 1)
                    .scaleEffect(isRec ? 0.86 : 1.0)
                    .clipped()
                    .allowsHitTesting(!isRec && !isBusyPhase)
                    .padding(.trailing, isRec ? 0 : 10)

                rightActionColumnModule(isRecordingStage: isRec)
                    .frame(width: rightW, height: 104)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .animation(morphAnimation, value: deckStage)
        }
        .frame(height: 104)
    }

    private var leftRecorderModule: some View {
        Button(action: onPrimaryOrbTap) {
            RecorderHardwarePadView(
                mode: orbMode,
                stage: deckStage,
                levels: state.snapshot.audioLevels,
                duration: state.snapshot.duration,
                isRealtimeMode: state.mode == .realtimeWS,
                isRealtimeConnected: state.snapshot.isRealtimeConnected
            )
            .opacity(isBusyPhase ? 0.90 : 1.0)
        }
        .buttonStyle(RecorderPadPressButtonStyle())
        .disabled(isBusyPhase)
    }

    private var centerTrackPointSquareModule: some View {
        TactileTrackPointKeyView(
            joystickActive: joystickActive,
            litUp: litDirections.up,
            litDown: litDirections.down,
            litLeft: litDirections.left,
            litRight: litDirections.right,
            domeOffset: domeOffset,
            isDisabled: isBusyPhase
        )
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard deckStage != .recording, !isBusyPhase else { return }
                    dragTranslation = value.translation

                    if !joystickActive {
                        activateJoystickMode()
                    }

                    let dist = hypot(value.translation.width, value.translation.height)
                    let maxR: CGFloat = 11
                    let scale = dist > maxR ? maxR / dist : 1
                    domeOffset = CGSize(
                        width: value.translation.width * scale,
                        height: value.translation.height * scale
                    )
                }
                .onEnded { _ in
                    joystickRepeatTask?.cancel()
                    joystickRepeatTask = nil
                    joystickActive = false
                    domeOffset = .zero
                    dragTranslation = .zero
                    litDirections = (false, false, false, false)
                }
        )
    }

    private func rightActionColumnModule(isRecordingStage: Bool) -> some View {
        ZStack {
            VStack(spacing: 8) {
                deleteKeyButton
                returnOrCommitKeyButton
            }
            .opacity(isRecordingStage ? 0 : 1)
            .scaleEffect(isRecordingStage ? 0.94 : 1.0)
            .allowsHitTesting(!isRecordingStage)

            Button(action: onCancelRecording) {
                TactileCancelKeyView()
            }
            .buttonStyle(TactileKeyPressButtonStyle())
            .opacity(isRecordingStage ? 1 : 0)
            .scaleEffect(isRecordingStage ? 1.0 : 0.94)
            .allowsHitTesting(isRecordingStage)
        }
    }

    private var deleteKeyButton: some View {
        TactileDeleteKeyView(
            isDisabled: isBusyPhase,
            isPressed: isDeleting
        )
        .allowsHitTesting(deckStage != .recording && !isBusyPhase)
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard deckStage != .recording, !isDeleting, !isBusyPhase else { return }
                    isDeleting = true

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
                    isDeleting = false
                    repeatDeleteTask?.cancel()
                    repeatDeleteTask = nil
                }
        )
    }

    private var returnOrCommitKeyButton: some View {
        Button {
            guard deckStage != .recording, !isBusyPhase else { return }
            onReturnTap()
        } label: {
            TactileReturnKeyView(
                isCommitMode: !state.draftBuffer.isEmpty,
                isDisabled: isBusyPhase
            )
        }
        .buttonStyle(TactileKeyPressButtonStyle())
        .disabled(deckStage == .recording || isBusyPhase)
    }

    private func activateJoystickMode() {
        guard !joystickActive else { return }
        joystickActive = true
        onTrackPointActivate()

        joystickRepeatTask?.cancel()
        joystickRepeatTask = Task { @MainActor in
            while !Task.isCancelled {
                let absX = abs(dragTranslation.width)
                let absY = abs(dragTranslation.height)
                let mag = max(absX, absY)

                guard mag >= 6 else {
                    litDirections = (false, false, false, false)
                    try? await Task.sleep(for: .milliseconds(55))
                    continue
                }

                let dy: Int = (absY >= absX * 0.75 && absY >= 6) ? (dragTranslation.height < 0 ? -1 : 1) : 0
                let dx: Int = (absX >= absY * 0.75 && absX >= 6) ? (dragTranslation.width < 0 ? -1 : 1) : 0
                litDirections = (dy < 0, dy > 0, dx < 0, dx > 0)

                let delayMs: Int
                if mag > 34 {
                    delayMs = 65
                } else if mag > 18 {
                    delayMs = 120
                } else {
                    delayMs = 200
                }

                onTrackPointStep(dx, dy)
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
        }
    }
}

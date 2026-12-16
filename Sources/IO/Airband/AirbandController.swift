// Adapted from Airband by Kaeden Murphy (https://tangled.org/kaeden.codes/airband), MIT License.

import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import Foundation
import Observation

enum AirbandModeState: Equatable, Sendable {
    case off
    case noSupportedDevice
    case enabling
    /// Turned off; btfo=0 and the wait for 'tacl' haven't finished yet.
    case disabling
    case activeHighStereo
    case activeLowOrDegraded(sampleRate: Double)
    case pendingMicReset
    /// Output is playing; btfo=1 now would land in 24 kHz Low Stereo, so wait for a pause.
    case pendingAudioPause
    case pausedForIdleOrLock(reason: String)
    /// The headset supports Stereo HFP but BTAudioHALPlugin reports `shal=0` because a Bluetooth
    /// keyboard/mouse/controller is connected. Re-engages on its own once `shal` returns to 1.
    case blockedByBluetoothHID(devices: [String])

    var badgeText: String {
        switch self {
        case .off: return "已关闭"
        case .noSupportedDevice: return "未连接 AirPods"
        case .enabling: return "正在切换…"
        case .disabling: return "正在关闭…"
        case .activeHighStereo: return "48 kHz 高品质立体声"
        case .activeLowOrDegraded(let rate):
            if rate > 0 && rate <= 16_000 {
                return "单声道（HID/旧版）"
            } else if rate > 0 {
                return "\(Int((rate / 1000.0).rounded())) kHz 立体声"
            }
            return "已启用"
        case .pendingMicReset: return "等待麦克风空闲"
        case .pendingAudioPause: return "暂停播放以切至 48 kHz"
        case .pausedForIdleOrLock(let reason): return "已暂停（\(reason)）"
        case .blockedByBluetoothHID: return "被蓝牙 HID 阻止"
        }
    }

    var shortBadgeText: String {
        switch self {
        case .off: return "已关闭"
        case .noSupportedDevice: return "未连接"
        case .enabling: return "切换中…"
        case .disabling: return "关闭中…"
        case .activeHighStereo: return "48 kHz"
        case .activeLowOrDegraded(let rate):
            if rate > 0 && rate <= 16_000 {
                return "16 kHz"
            } else if rate > 0 {
                return "\(Int((rate / 1000.0).rounded())) kHz"
            }
            return "已启用"
        case .pendingMicReset: return "等待麦克风"
        case .pendingAudioPause: return "暂停切 48k"
        case .pausedForIdleOrLock(let reason): return "暂停·\(reason)"
        case .blockedByBluetoothHID: return "HID 阻止"
        }
    }

    /// CoreAudio/Bluetooth is mid-switch; the UI shows a spinner.
    var isTransitioning: Bool {
        switch self {
        case .enabling, .disabling: return true
        default: return false
        }
    }

    var isActivelyEngaged: Bool {
        switch self {
        case .enabling, .activeHighStereo, .activeLowOrDegraded:
            return true
        case .off, .disabling, .noSupportedDevice, .pendingMicReset, .pendingAudioPause, .pausedForIdleOrLock,
             .blockedByBluetoothHID:
            return false
        }
    }

    var menuBarTag: String? {
        switch self {
        case .activeHighStereo:
            return "48k"
        case .pendingMicReset, .pendingAudioPause, .enabling, .disabling:
            return "…"
        case .activeLowOrDegraded(let rate):
            return rate <= 16_000 ? "16k" : "24k"
        case .off, .noSupportedDevice, .pausedForIdleOrLock, .blockedByBluetoothHID:
            return nil
        }
    }
}

private final class LogObserverToken: @unchecked Sendable {
    private let id: UUID

    init(id: UUID) {
        self.id = id
    }

    deinit {
        AirbandEventLog.shared.removeObserver(id)
    }
}

@Observable
@MainActor
final class AirbandController {
    private(set) var headsets: [BluetoothHeadsetDevice] = []
    private(set) var selectedHeadset: BluetoothHeadsetDevice?
    private(set) var state: AirbandModeState = .noSupportedDevice
    private(set) var isKeeperHolding: Bool = false
    private(set) var micAuthStatus: AVAuthorizationStatus
    /// Names of connected Bluetooth keyboards/mice/controllers, fetched only while the selected
    /// headset is HID-blocked or in 16 kHz mono.
    private(set) var connectedHIDDevices: [String] = []
    private(set) var eventLogs: [String] = []

    var isEnabled: Bool {
        didSet {
            if isEnabled != oldValue {
                handleToggleChanged()
            }
        }
    }

    var prewarmMic: Bool {
        didSet {
            if prewarmMic != oldValue {
                handlePrewarmChanged()
            }
        }
    }

    var autoEnableOnConnect: Bool

    /// Release High Stereo when the Mac goes to sleep (default on).
    var pauseOnSleep: Bool {
        didSet {
            if pauseOnSleep != oldValue { recomputeState() }
        }
    }

    /// Release High Stereo when the screen locks (default off, so locking
    /// doesn't drop you out of High Stereo mid-call or mid-song).
    var pauseOnScreenLock: Bool {
        didSet {
            if pauseOnScreenLock != oldValue { recomputeState() }
        }
    }

    var deferReleaseWhilePlaying: Bool
    var idleTimeout: AirbandIdleTimeout

    var selectedOutputUID: String? {
        didSet {
            if selectedOutputUID != oldValue && isMonitoringActive {
                refreshDevices()
            }
        }
    }

    @ObservationIgnored var onAutoEnabled: (@MainActor () -> Void)?
    @ObservationIgnored var onHeadsetsChanged: (@MainActor () -> Void)?

    @ObservationIgnored private let hardware: BluetoothAudioHardwareProviding
    @ObservationIgnored private let timing: HighStereoTimingConfig
    @ObservationIgnored private let micAuthorization: () -> AVAuthorizationStatus
    @ObservationIgnored private let volumeController: StereoHFPVolumeController
    @ObservationIgnored private let engine: HighStereoTransitionEngine
    /// btfo writes and InputKeeper start/stop, serialized by `engine`.
    @ObservationIgnored private let hardwareQueue: DispatchQueue
    /// Device scans and listener (re)registration; kept off `hardwareQueue` so a scan never waits behind a transition.
    @ObservationIgnored private let discoveryQueue = DispatchQueue(label: "com.shawn.voiceinput.airband.discovery", qos: .userInitiated)
    @ObservationIgnored private let listenerRegistry: DeviceListenerRegistry
    @ObservationIgnored private let isMonitoringActive: Bool
    @ObservationIgnored private var logObserverToken: LogObserverToken?
    @ObservationIgnored private var isApplyingSettings = false

    // Transition bookkeeping (main actor). The engine owns the hardware truth on `hardwareQueue`.
    @ObservationIgnored private var opGeneration: UInt64 = 0
    @ObservationIgnored private var activeBtfoDeviceID: AudioDeviceID = 0
    @ObservationIgnored private var activeInputDeviceID: AudioDeviceID = 0
    @ObservationIgnored private var engageInFlight = false
    @ObservationIgnored private var releasesInFlight = 0
    /// Waiting for another app's mic session to end ('tsco' -> 'tacl') before btfo=1.
    @ObservationIgnored private var pendingDeviceID: AudioDeviceID = 0
    /// Waiting for output playback to stop before btfo=1.
    @ObservationIgnored private var pendingAudioPauseDeviceID: AudioDeviceID = 0
    @ObservationIgnored private var audioPauseRecheck: Task<Void, Never>?
    /// InputKeeper was skipped because 'avcp' hadn't reached 'tsco'; start it once discovery sees 'tsco'.
    @ObservationIgnored private var keeperDeferredUntilSCO = false
    @ObservationIgnored private var keeperStartInFlight = false
    @ObservationIgnored private var lastAttemptedKeeperInputID: AudioDeviceID = 0
    @ObservationIgnored private var lowStereoRecoveryUsed = false
    @ObservationIgnored private var lowStereoLoggedForGeneration: UInt64?
    @ObservationIgnored private var postRecordingRecoveryTask: Task<Void, Never>?

    @ObservationIgnored private var discoveryInFlight = false
    @ObservationIgnored private var discoveryPending = false

    @ObservationIgnored private var isScreenLocked = false
    @ObservationIgnored private var isSleeping = false
    @ObservationIgnored private var isIdlePaused = false
    @ObservationIgnored private var isRecordingActive = false

    @ObservationIgnored private var idleTimer: Timer?
    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var distributedObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastKnownConnectedUIDs: Set<String> = []

    @ObservationIgnored private let hidLister: BluetoothHIDDeviceListing
    @ObservationIgnored private let hidRefreshInterval: TimeInterval
    @ObservationIgnored private var hidFetchInFlight = false
    @ObservationIgnored private var lastHIDFetch: Date?
    @ObservationIgnored private var wasBlockedByHID = false

    /// - Parameter integratesWithSystem: Pass `false` in tests to skip sleep/lock observers and the idle timer.
    /// - Parameter startMonitoring: Pass `false` for inactive/preview instances so CoreAudio listeners are not installed.
    init(
        hardware: BluetoothAudioHardwareProviding = CoreAudioBluetoothHardware.shared,
        inputKeeper: InputKeeperControlling = InputKeeper(),
        timing: HighStereoTimingConfig = .default,
        volumeConfig: StereoHFPTransitionConfig = .default,
        volumeArbiter: OutputVolumeArbiter? = nil,
        micAuthorization: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) },
        integratesWithSystem: Bool = true,
        startMonitoring: Bool = true,
        hidLister: BluetoothHIDDeviceListing = IORegistryBluetoothHIDLister(),
        hidRefreshInterval: TimeInterval = 15,
        initialSettings: AppSettings = .default
    ) {
        self.hardware = hardware
        self.timing = timing
        self.micAuthorization = micAuthorization
        self.micAuthStatus = micAuthorization()
        self.hidLister = hidLister
        self.hidRefreshInterval = hidRefreshInterval
        self.isMonitoringActive = startMonitoring

        self.isEnabled = initialSettings.airbandEnabled
        self.prewarmMic = initialSettings.airbandPrewarmMic
        self.autoEnableOnConnect = initialSettings.airbandAutoEnableOnConnect
        self.pauseOnSleep = initialSettings.airbandPauseOnSleep
        self.pauseOnScreenLock = initialSettings.airbandPauseOnScreenLock
        self.deferReleaseWhilePlaying = initialSettings.airbandDeferReleaseWhilePlaying
        self.idleTimeout = initialSettings.airbandIdleTimeout
        self.selectedOutputUID = initialSettings.airbandSelectedOutputUID

        let hwQueue = Self.makeHardwareQueue()
        self.hardwareQueue = hwQueue
        let volume = StereoHFPVolumeController(hardware: hardware, config: volumeConfig, arbiter: volumeArbiter)
        self.volumeController = volume
        self.engine = HighStereoTransitionEngine(
            hardware: hardware,
            keeper: inputKeeper,
            volume: volume,
            timing: timing,
            queue: hwQueue
        )
        self.listenerRegistry = DeviceListenerRegistry(hardware: hardware, listenerQueue: Self.makeListenerQueue())

        guard startMonitoring else { return }

        self.eventLogs = AirbandEventLog.shared.formattedLines()
        let observerID = AirbandEventLog.shared.addObserver { [weak self] in
            Self.onMain {
                self?.eventLogs = AirbandEventLog.shared.formattedLines()
            }
        }
        self.logObserverToken = LogObserverToken(id: observerID)

        inputKeeper.onDeviceDied = { [weak self] deadID in
            Task { @MainActor in
                self?.handleInputDeviceDied(deadID)
            }
        }

        listenerRegistry.onChange = { [weak self] in
            Task { @MainActor in
                self?.refreshDevices()
            }
        }
        let registry = listenerRegistry
        discoveryQueue.async {
            registry.installSystemListeners()
        }

        if integratesWithSystem {
            installLifecycleObservers()
            startIdleTimer()
        }

        // The first scan's results engage automatically if Airband was left on or auto-enable fires.
        refreshDevices()
    }

    static func makeInactive(initialSettings: AppSettings = .default) -> AirbandController {
        AirbandController(
            micAuthorization: { .notDetermined },
            integratesWithSystem: false,
            startMonitoring: false,
            initialSettings: initialSettings
        )
    }

    static func makePreview(
        headsets: [BluetoothHeadsetDevice],
        selectedHeadset: BluetoothHeadsetDevice?,
        state: AirbandModeState,
        isEnabled: Bool,
        isKeeperHolding: Bool,
        connectedHIDDevices: [String] = [],
        eventLogs: [String] = []
    ) -> AirbandController {
        let controller = makeInactive()
        controller.seedPreview(
            headsets: headsets,
            selectedHeadset: selectedHeadset,
            state: state,
            isEnabled: isEnabled,
            isKeeperHolding: isKeeperHolding,
            connectedHIDDevices: connectedHIDDevices,
            eventLogs: eventLogs
        )
        return controller
    }

    func seedPreview(
        headsets: [BluetoothHeadsetDevice],
        selectedHeadset: BluetoothHeadsetDevice?,
        state: AirbandModeState,
        isEnabled: Bool,
        isKeeperHolding: Bool,
        connectedHIDDevices: [String] = [],
        eventLogs: [String] = []
    ) {
        isApplyingSettings = true
        self.headsets = headsets
        self.selectedHeadset = selectedHeadset
        self.state = state
        self.isEnabled = isEnabled
        self.isKeeperHolding = isKeeperHolding
        self.connectedHIDDevices = connectedHIDDevices
        self.selectedOutputUID = selectedHeadset?.outputUID
        self.micAuthStatus = .authorized
        self.eventLogs = eventLogs
        isApplyingSettings = false
    }

    // MARK: - Computed UI Helpers

    var canToggle: Bool {
        selectedHeadset.map { $0.canUseStereoHFP || $0.isBlockedByHID } ?? false
    }

    var shouldShowInPopover: Bool {
        if canToggle || state.isActivelyEngaged {
            return true
        }
        switch state {
        case .pendingMicReset, .pendingAudioPause, .pausedForIdleOrLock, .blockedByBluetoothHID:
            return true
        case .off, .noSupportedDevice, .enabling, .disabling, .activeHighStereo, .activeLowOrDegraded:
            return false
        }
    }

    var menuBarBadgeText: String? {
        state.menuBarTag
    }

    var deviceSubtitle: String {
        guard let device = selectedHeadset else {
            return "请连接 AirPods Pro 2+、AirPods 4 或 AirPods Max 2"
        }
        if device.isBlockedByHID {
            return connectedHIDDevices.isEmpty
                ? "被蓝牙键盘/鼠标阻止"
                : "被 \(connectedHIDDevices.joined(separator: "、")) 阻止"
        }
        if !device.canUseStereoHFP {
            return "不支持立体声 HFP"
        }
        var parts: [String] = []
        if device.isHighStereo {
            parts.append("高品质立体声")
        } else if device.isLowStereo {
            parts.append("低品质立体声")
        } else if device.isDegradedMono {
            parts.append("单声道")
        } else if device.isInA2DP {
            parts.append("A2DP")
        } else {
            parts.append("标准")
        }
        if device.nominalSampleRate > 0 {
            parts.append(device.formattedSampleRate)
        }
        if isKeeperHolding {
            parts.append("麦克风就绪")
        } else if device.isInputRunning {
            parts.append("麦克风使用中")
        }
        return parts.joined(separator: " · ")
    }

    var contextualNotice: String? {
        if case .blockedByBluetoothHID(let devices) = state {
            if devices.isEmpty {
                return "断开蓝牙键盘/鼠标以恢复 48 kHz 立体声"
            }
            return "断开 \(devices.joined(separator: "、")) 以恢复 48 kHz"
        }
        if case .pendingMicReset = state {
            return "正在等待当前麦克风会话暂停…"
        }
        if case .pendingAudioPause = state {
            return "短暂暂停音频播放后将切至 48 kHz"
        }
        if case .activeLowOrDegraded(let rate) = state, rate > 0, rate <= 16_000 {
            return "已降至 16 kHz 单声道（蓝牙 HID 干扰）"
        }
        if prewarmMic && (micAuthStatus == .denied || micAuthStatus == .restricted) {
            return "开启即时麦克风（<100ms）需要麦克风权限"
        }
        return nil
    }

    var needsMicrophonePermissionNotice: Bool {
        prewarmMic && (micAuthStatus == .denied || micAuthStatus == .restricted)
    }

    // MARK: - Settings Sync & Public Actions

    func applySettings(_ settings: AppSettings) {
        isApplyingSettings = true
        defer { isApplyingSettings = false }

        if autoEnableOnConnect != settings.airbandAutoEnableOnConnect {
            autoEnableOnConnect = settings.airbandAutoEnableOnConnect
        }
        if pauseOnSleep != settings.airbandPauseOnSleep {
            pauseOnSleep = settings.airbandPauseOnSleep
        }
        if pauseOnScreenLock != settings.airbandPauseOnScreenLock {
            pauseOnScreenLock = settings.airbandPauseOnScreenLock
        }
        if deferReleaseWhilePlaying != settings.airbandDeferReleaseWhilePlaying {
            deferReleaseWhilePlaying = settings.airbandDeferReleaseWhilePlaying
        }
        if idleTimeout != settings.airbandIdleTimeout {
            idleTimeout = settings.airbandIdleTimeout
        }
        if selectedOutputUID != settings.airbandSelectedOutputUID {
            selectedOutputUID = settings.airbandSelectedOutputUID
        }
        if prewarmMic != settings.airbandPrewarmMic {
            prewarmMic = settings.airbandPrewarmMic
        }
        if isEnabled != settings.airbandEnabled {
            isEnabled = settings.airbandEnabled
        }
    }

    func handleMicrophonePermissionUpdated() {
        let auth = micAuthorization()
        micAuthStatus = auth
        guard isMonitoringActive, !isRecordingActive else { return }
        if auth == .authorized && isEnabled && prewarmMic && activeBtfoDeviceID != 0 && !engageInFlight {
            keeperStartInFlight = false
            lastAttemptedKeeperInputID = 0
            startKeeperForCurrentDevice()
        }
    }

    func requestMicrophonePermission() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                self.micAuthStatus = self.micAuthorization()
                AirbandEventLog.shared.log("Microphone permission \(granted ? "granted" : "denied")")
                if granted && self.isEnabled && self.prewarmMic && self.activeBtfoDeviceID != 0 && !self.engageInFlight && !self.isRecordingActive {
                    self.startKeeperForCurrentDevice()
                }
            }
        }
    }

    /// Marks active in-process recording while preserving an already-warm `InputKeeper` IOProc
    /// so `AudioRecordingService` can tap it with zero teardown/rebuild stall.
    func beginRecordingSession() {
        isRecordingActive = true
        cancelAudioPauseRecheck()
        cancelPostRecordingRecovery()
        engine.setRecordingActive(true)
    }

    /// Suppresses deferred Airband recovery/keeper starts, releases any active `InputKeeper` hold,
    /// and drains `hardwareQueue` off the main actor before `AudioRecordingService` falls back to `AVAudioEngine`.
    func prepareForFallbackCapture() async {
        isRecordingActive = true
        cancelAudioPauseRecheck()
        cancelPostRecordingRecovery()
        isKeeperHolding = false
        keeperStartInFlight = false
        lastAttemptedKeeperInputID = 0
        if engageInFlight {
            bumpGeneration()
            engageInFlight = false
        }
        recomputeState()

        let engineRef = engine
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async {
                engineRef.prepareForFallbackCapture()
                continuation.resume()
            }
        }
    }

    func endRecordingSession() {
        isRecordingActive = false
        engine.setRecordingActive(false)
        lastAttemptedKeeperInputID = 0
        guard isMonitoringActive else { return }

        let delay = timing.postRecordingRecoveryDelay
        guard delay > 0 else {
            performPostRecordingRecovery()
            return
        }

        cancelPostRecordingRecovery()
        postRecordingRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.postRecordingRecoveryTask = nil
            guard !self.isRecordingActive else { return }
            self.performPostRecordingRecovery()
        }
    }

    private func performPostRecordingRecovery() {
        guard isMonitoringActive, !isRecordingActive else { return }
        if isEnabled && prewarmMic && activeBtfoDeviceID != 0 && !isKeeperHolding && !engageInFlight && !isPausedForSystemEvent {
            startKeeperForCurrentDevice()
        }
        if isEnabled && !isPausedForSystemEvent && (pendingAudioPauseDeviceID != 0 || selectedHeadset?.isLowStereo == true) {
            refreshDevices()
        }
    }

    private var isPostRecordingRecoveryDeferred: Bool {
        postRecordingRecoveryTask != nil
    }

    private func cancelPostRecordingRecovery() {
        postRecordingRecoveryTask?.cancel()
        postRecordingRecoveryTask = nil
    }

    func copyDiagnosticsLog() {
        let dump = AirbandEventLog.shared.formattedDump()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(dump, forType: .string)
    }

    func clearEventLog() {
        AirbandEventLog.shared.clear()
        eventLogs = []
    }

    /// Blocks until InputKeeper is stopped and btfo=0 is sent (after any queued transitions), so
    /// AirPods aren't left in Stereo HFP when the app quits. Safe to call more than once.
    func shutdownForTermination() {
        removeLifecycleObservers()
        guard isMonitoringActive else { return }
        AirbandEventLog.shared.log("App terminating; cleaning up Stereo HFP")
        bumpGeneration()
        cancelAudioPauseRecheck()
        cancelPostRecordingRecovery()
        let inputID = activeInputDeviceID
        activeBtfoDeviceID = 0
        activeInputDeviceID = 0
        engageInFlight = false
        keeperStartInFlight = false
        lastAttemptedKeeperInputID = 0
        isKeeperHolding = false
        engine.shutdownSynchronously(inputID: inputID)
        volumeController.reset()
    }

    // MARK: - Device Discovery

    /// Schedules a device scan on `discoveryQueue` and publishes the result on the main actor.
    /// Bursts collapse to at most one scan in flight plus one pending rescan.
    func refreshDevices() {
        guard isMonitoringActive else { return }
        if discoveryInFlight {
            discoveryPending = true
            return
        }
        discoveryInFlight = true

        let hw = hardware
        let registry = listenerRegistry
        let preferredUID = selectedOutputUID
        discoveryQueue.async { [weak self] in
            let discovered = autoreleasepool {
                let found = hw.discoverBluetoothHeadsets()
                registry.observe(Self.resolveSelection(in: found, preferredUID: preferredUID))
                return found
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishDiscovery(discovered)
                }
            }
        }
    }

    private nonisolated static func resolveSelection(
        in discovered: [BluetoothHeadsetDevice],
        preferredUID: String?
    ) -> BluetoothHeadsetDevice? {
        if let uid = preferredUID, let matched = discovered.first(where: { $0.outputUID == uid }) {
            return matched
        }
        return discovered.first
    }

    private func finishDiscovery(_ discovered: [BluetoothHeadsetDevice]) {
        discoveryInFlight = false
        applyDiscovery(discovered)
        if discoveryPending {
            discoveryPending = false
            refreshDevices()
        }
    }

    private func applyDiscovery(_ discovered: [BluetoothHeadsetDevice]) {
        let currentUIDs = Set(discovered.map(\.outputUID))
        let newlyConnected = currentUIDs.subtracting(lastKnownConnectedUIDs)
        let topologyChanged = currentUIDs != lastKnownConnectedUIDs
        lastKnownConnectedUIDs = currentUIDs

        headsets = discovered
        selectedHeadset = Self.resolveSelection(in: discovered, preferredUID: selectedOutputUID)
        micAuthStatus = micAuthorization()

        if topologyChanged {
            onHeadsetsChanged?()
        }

        // Clean up if our previously active btfo device disappeared
        if activeBtfoDeviceID != 0 && !discovered.contains(where: { $0.outputDeviceID == activeBtfoDeviceID }) {
            AirbandEventLog.shared.log("Active Stereo HFP device \(activeBtfoDeviceID) disconnected")
            let goneID = activeBtfoDeviceID
            bumpGeneration()
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            engageInFlight = false
            keeperStartInFlight = false
            lastAttemptedKeeperInputID = 0
            isKeeperHolding = false
            engine.forget(outputID: goneID)
        }

        handleHIDBlocking()

        // Auto-enable when supported AirPods connect
        if autoEnableOnConnect && !isEnabled,
           let headset = selectedHeadset,
           headset.canUseStereoHFP,
           newlyConnected.contains(headset.outputUID) {
            AirbandEventLog.shared.log("Auto-enabling High Stereo for newly connected \(headset.name)")
            isEnabled = true
            onAutoEnabled?()
            return
        }

        guard isEnabled, !isPausedForSystemEvent,
              let headset = selectedHeadset, headset.canUseStereoHFP
        else {
            recomputeState()
            return
        }
        let outputID = headset.outputDeviceID

        // Another app's mic session holds 'tsco'; btfo=1 waits until it drops back to A2DP ('tacl').
        if pendingDeviceID == outputID {
            if headset.isInA2DP {
                AirbandEventLog.shared.log("Mic went idle (returned to A2DP); applying pending btfo=1 on \(headset.name)")
                pendingDeviceID = 0
                engage(headset: headset)
            } else {
                recomputeState()
            }
            return
        }

        // Output was playing; engage once DeviceIsRunningSomewhere reports it idle.
        if pendingAudioPauseDeviceID == outputID {
            if headset.isOutputRunning || isRecordingActive {
                cancelAudioPauseRecheck()
            } else {
                scheduleAudioPauseRecheck()
            }
            recomputeState()
            return
        }

        if activeBtfoDeviceID != outputID {
            // Idle, or the user picked a different headset.
            engage(headset: headset)
            return
        }

        if let discoveredInputID = headset.inputDeviceID,
           discoveredInputID != 0,
           activeInputDeviceID != discoveredInputID,
           !isKeeperHolding {
            activeInputDeviceID = discoveredInputID
        }

        let needsLateKeeperStart = prewarmMic
            && !isKeeperHolding
            && !keeperStartInFlight
            && !isRecordingActive
            && !isPostRecordingRecoveryDeferred
            && micAuthStatus == .authorized
            && (headset.inputDeviceID ?? 0) != 0
            && headset.inputDeviceID != lastAttemptedKeeperInputID

        if (keeperDeferredUntilSCO || needsLateKeeperStart)
            && headset.isInSCO
            && !engageInFlight
            && !isPostRecordingRecoveryDeferred {
            keeperDeferredUntilSCO = false
            if prewarmMic && !isRecordingActive {
                startKeeperForCurrentDevice()
            }
        }

        if !isRecordingActive && !isPostRecordingRecoveryDeferred {
            recoverFromLowStereoIfNeeded(headset)
        }
        recomputeState()
    }

    // MARK: - Bluetooth HID blocking

    /// A connected Bluetooth keyboard/mouse clears `'shal'`. Release Stereo HFP while blocked so the
    /// next scan after `'shal'` returns to 1 runs a clean engage, and fetch the HID names for the UI.
    private func handleHIDBlocking() {
        let headset = selectedHeadset
        let blocked = headset?.isBlockedByHID ?? false

        if blocked != wasBlockedByHID {
            wasBlockedByHID = blocked
            if let headset {
                AirbandEventLog.shared.log(
                    blocked
                        ? "Stereo HFP blocked on \(headset.name): a Bluetooth keyboard/mouse is connected (shal=0)"
                        : "Stereo HFP allowed again on \(headset.name) (shal=1)"
                )
            }
            if !blocked {
                lowStereoRecoveryUsed = false
            }
        }

        if blocked, isEnabled,
           activeBtfoDeviceID != 0 || pendingDeviceID != 0 || pendingAudioPauseDeviceID != 0 {
            disengage(reason: "Stereo HFP blocked by Bluetooth HID")
        }

        if blocked || headset?.isDegradedMono == true {
            refreshHIDDevicesIfNeeded()
        } else if !connectedHIDDevices.isEmpty || lastHIDFetch != nil {
            connectedHIDDevices = []
            lastHIDFetch = nil
        }
    }

    /// Reads HID device names from the IORegistry off the main thread, at most once per `hidRefreshInterval`.
    private func refreshHIDDevicesIfNeeded() {
        guard !hidFetchInFlight else { return }
        if let last = lastHIDFetch, Date().timeIntervalSince(last) < hidRefreshInterval {
            return
        }
        hidFetchInFlight = true
        lastHIDFetch = Date()
        let lister = hidLister
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let names = lister.connectedHIDDeviceNames()
            Self.onMain {
                guard let self else { return }
                self.hidFetchInFlight = false
                guard let names else { return }
                let stillRelevant = self.selectedHeadset.map { $0.isBlockedByHID || $0.isDegradedMono } ?? false
                guard stillRelevant, names != self.connectedHIDDevices else { return }
                self.connectedHIDDevices = names
                if !names.isEmpty {
                    AirbandEventLog.shared.log("Connected Bluetooth HID: \(names.joined(separator: ", "))")
                }
                self.recomputeState()
            }
        }
    }

    // MARK: - Core State Machine

    private var isPausedForSystemEvent: Bool {
        (pauseOnSleep && isSleeping) || (pauseOnScreenLock && isScreenLocked) || isIdlePaused
    }

    private func handleToggleChanged() {
        guard isMonitoringActive else {
            if !isApplyingSettings {
                recomputeState()
            }
            return
        }
        isIdlePaused = false
        pendingDeviceID = 0
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()
        cancelPostRecordingRecovery()
        if isEnabled {
            lowStereoRecoveryUsed = false
            engageIfPossible()
        } else {
            disengage(reason: "manual toggle off")
        }
    }

    private func handlePrewarmChanged() {
        guard isMonitoringActive, isEnabled, activeBtfoDeviceID != 0, !engageInFlight else { return }
        if prewarmMic {
            if !isRecordingActive {
                keeperStartInFlight = false
                lastAttemptedKeeperInputID = 0
                startKeeperForCurrentDevice()
            }
        } else {
            keeperDeferredUntilSCO = false
            keeperStartInFlight = false
            lastAttemptedKeeperInputID = 0
            engine.stopKeeper { [weak self] in
                Self.onMain { self?.isKeeperHolding = false }
            }
        }
    }

    private func engageIfPossible() {
        guard isEnabled, !isPausedForSystemEvent,
              let headset = selectedHeadset, headset.canUseStereoHFP
        else {
            recomputeState()
            return
        }
        engage(headset: headset)
    }

    private func engage(headset: BluetoothHeadsetDevice) {
        let outputID = headset.outputDeviceID
        guard outputID != 0, headset.canUseStereoHFP else {
            recomputeState()
            return
        }

        // Already engaged (or engaging) on this device
        if activeBtfoDeviceID == outputID {
            if !engageInFlight && prewarmMic && !isKeeperHolding && !isRecordingActive && headset.isInSCO {
                startKeeperForCurrentDevice()
            }
            recomputeState()
            return
        }

        // Release any previous device first; the engine runs the release before this engage.
        if activeBtfoDeviceID != 0 {
            disengage(reason: "switching devices")
        }

        // Apple only upgrades to 48 kHz High Stereo when output IO is idle at btfo=1
        // (BTUnifiedAudioDevice::SetFormat checks the virtual output device's IO count).
        if headset.isOutputRunning {
            if pendingAudioPauseDeviceID != outputID {
                AirbandEventLog.shared.log(
                    "Audio is playing on \(headset.name); waiting for playback to pause before btfo=1 so it lands in 48 kHz instead of 24 kHz"
                )
            }
            pendingAudioPauseDeviceID = outputID
            recomputeState()
            return
        }

        pendingDeviceID = 0
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()

        let gen = bumpGeneration()
        let inputID = headset.inputDeviceID ?? 0
        activeBtfoDeviceID = outputID
        activeInputDeviceID = inputID
        engageInFlight = true
        keeperDeferredUntilSCO = false
        keeperStartInFlight = false
        lastAttemptedKeeperInputID = 0
        state = .enabling

        let micAuth = micAuthorization()
        micAuthStatus = micAuth
        if prewarmMic && inputID != 0 && micAuth == .notDetermined {
            requestMicrophonePermission()
        }
        let holdInput = prewarmMic && inputID != 0 && micAuth == .authorized && !isRecordingActive

        AirbandEventLog.shared.log("Engaging High Stereo HFP on \(headset.name) (output=\(outputID), input=\(inputID))")

        engine.engage(outputID: outputID, inputID: inputID, holdInput: holdInput, generation: gen) { [weak self] outcome in
            Self.onMain {
                self?.handleEngageOutcome(outcome, outputID: outputID, generation: gen, wantedKeeper: holdInput)
            }
        }
    }

    private func handleEngageOutcome(
        _ outcome: HighStereoEngageOutcome,
        outputID: AudioDeviceID,
        generation gen: UInt64,
        wantedKeeper: Bool
    ) {
        guard gen == opGeneration, activeBtfoDeviceID == outputID else { return }
        engageInFlight = false

        switch outcome {
        case .engaged(let keeperHolding, let reachedSCO):
            isKeeperHolding = keeperHolding
            keeperDeferredUntilSCO = wantedKeeper && !reachedSCO
            refreshDevices()
            for delay in timing.postEngageRefreshDelays {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.opGeneration == gen else { return }
                        self.refreshDevices()
                    }
                }
            }
        case .outputBusy:
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            pendingAudioPauseDeviceID = outputID
            refreshDevices()
        case .waitingForA2DP:
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            pendingDeviceID = outputID
            AirbandEventLog.shared.log("Device \(outputID) is already in SCO; waiting for A2DP before setting btfo=1")
            refreshDevices()
        case .failed(let status):
            activeBtfoDeviceID = 0
            activeInputDeviceID = 0
            AirbandEventLog.shared.log("Engaging High Stereo on device \(outputID) failed (\(status))")
        case .cancelled:
            break
        }
        recomputeState()
    }

    private func disengage(reason: String) {
        bumpGeneration()
        pendingDeviceID = 0
        pendingAudioPauseDeviceID = 0
        cancelAudioPauseRecheck()
        cancelPostRecordingRecovery()
        keeperDeferredUntilSCO = false
        keeperStartInFlight = false
        lastAttemptedKeeperInputID = 0
        engageInFlight = false
        isKeeperHolding = false

        let outputID = activeBtfoDeviceID
        let inputID = activeInputDeviceID
        activeBtfoDeviceID = 0
        activeInputDeviceID = 0

        guard outputID != 0 else {
            engine.stopKeeper {}
            recomputeState()
            return
        }

        AirbandEventLog.shared.log("Disengaging High Stereo HFP on device \(outputID) (\(reason))")
        releasesInFlight += 1
        engine.release(outputID: outputID, inputID: inputID, reason: reason) { [weak self] in
            Self.onMain {
                guard let self else { return }
                self.releasesInFlight -= 1
                self.refreshDevices()
            }
        }
        recomputeState()
    }

    private func startKeeperForCurrentDevice() {
        guard !isRecordingActive, !keeperStartInFlight else { return }
        let outputID = activeBtfoDeviceID
        guard outputID != 0, let inputID = selectedHeadset?.inputDeviceID, inputID != 0 else {
            return
        }
        let auth = micAuthorization()
        micAuthStatus = auth
        switch auth {
        case .authorized:
            let gen = opGeneration
            activeInputDeviceID = inputID
            lastAttemptedKeeperInputID = inputID
            keeperStartInFlight = true
            engine.startKeeper(outputID: outputID, inputID: inputID) { [weak self] held in
                Self.onMain {
                    guard let self, self.opGeneration == gen else { return }
                    self.keeperStartInFlight = false
                    self.isKeeperHolding = held
                }
            }
        case .notDetermined:
            requestMicrophonePermission()
        case .denied, .restricted:
            AirbandEventLog.shared.log("InputKeeper skipped: microphone permission not granted (btfo=1 still active)")
            isKeeperHolding = false
        @unknown default:
            break
        }
    }

    private func handleInputDeviceDied(_ deadID: AudioDeviceID) {
        isKeeperHolding = false
        keeperStartInFlight = false
        lastAttemptedKeeperInputID = 0
        if activeBtfoDeviceID != 0, activeInputDeviceID == deadID {
            disengage(reason: "input device died")
        } else {
            refreshDevices()
        }
    }

    // MARK: - Output-idle gating and 24 kHz recovery

    private func scheduleAudioPauseRecheck() {
        guard audioPauseRecheck == nil else { return }
        let delay = timing.audioPauseRecheckDelay
        audioPauseRecheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.audioPauseRecheck = nil
            guard self.isEnabled, !self.isPausedForSystemEvent, !self.isRecordingActive,
                  let headset = self.selectedHeadset,
                  headset.outputDeviceID == self.pendingAudioPauseDeviceID,
                  !headset.isOutputRunning
            else { return }
            // The engine re-checks output IO on hardwareQueue right before btfo=1.
            AirbandEventLog.shared.log("Playback paused on \(headset.name); engaging 48 kHz High Stereo")
            self.engage(headset: headset)
        }
    }

    private func cancelAudioPauseRecheck() {
        audioPauseRecheck?.cancel()
        audioPauseRecheck = nil
    }

    /// If btfo=1 still landed in 24 kHz Low Stereo (output started between our check and Apple's),
    /// cycle once per enable: release -> wait for 'tacl' -> re-engage while output is idle.
    private func recoverFromLowStereoIfNeeded(_ headset: BluetoothHeadsetDevice) {
        guard headset.isLowStereo, !engageInFlight, releasesInFlight == 0 else { return }

        if lowStereoLoggedForGeneration != opGeneration {
            lowStereoLoggedForGeneration = opGeneration
            AirbandEventLog.shared.log(
                "\(headset.name) settled in \(headset.formattedSampleRate) Low Stereo, not 48 kHz: BTAudioHALPlugin skips the High Stereo upgrade when output IO is running at btfo=1"
                    + (lowStereoRecoveryUsed ? "; automatic recovery already used this session" : "")
            )
        }
        guard !lowStereoRecoveryUsed else { return }
        if headset.isOutputRunning {
            return
        }
        lowStereoRecoveryUsed = true
        AirbandEventLog.shared.log("Output is idle; cycling btfo 1 -> 0 -> 1 on \(headset.name) to recover 48 kHz")
        disengage(reason: "recovering from 24 kHz Low Stereo")
        engage(headset: headset)
    }

    private func recomputeState() {
        if let headset = selectedHeadset, headset.isBlockedByHID {
            state = .blockedByBluetoothHID(devices: connectedHIDDevices)
            return
        }
        guard let headset = selectedHeadset, headset.canUseStereoHFP else {
            state = .noSupportedDevice
            return
        }

        if !isEnabled {
            state = releasesInFlight > 0 ? .disabling : .off
            return
        }

        if pauseOnSleep && isSleeping {
            state = .pausedForIdleOrLock(reason: "睡眠")
            return
        }

        if pauseOnScreenLock && isScreenLocked {
            state = .pausedForIdleOrLock(reason: "锁屏")
            return
        }

        if isIdlePaused {
            state = .pausedForIdleOrLock(reason: "闲置")
            return
        }

        if pendingDeviceID == headset.outputDeviceID {
            state = .pendingMicReset
            return
        }

        if pendingAudioPauseDeviceID == headset.outputDeviceID {
            state = .pendingAudioPause
            return
        }

        if activeBtfoDeviceID == headset.outputDeviceID {
            if engageInFlight {
                state = .enabling
            } else if headset.isHighStereo {
                state = .activeHighStereo
            } else if headset.isInSCO {
                state = .activeLowOrDegraded(sampleRate: headset.nominalSampleRate)
            } else {
                state = .enabling
            }
            return
        }

        state = releasesInFlight > 0 ? .enabling : .off
    }

    private nonisolated static func makeHardwareQueue() -> DispatchQueue {
        DispatchQueue(label: "com.shawn.voiceinput.airband.hardwareOps", qos: .userInitiated)
    }

    private nonisolated static func makeListenerQueue() -> DispatchQueue {
        DispatchQueue(label: "com.shawn.voiceinput.airband.deviceListeners", qos: .userInitiated)
    }

    @discardableResult
    private func bumpGeneration() -> UInt64 {
        opGeneration &+= 1
        engine.noteRequest(generation: opGeneration)
        return opGeneration
    }

    /// Hops to the main actor in FIFO order, so engine completions apply in the order the engine ran them.
    private nonisolated static func onMain(_ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated(body)
        }
    }

    // MARK: - Lifecycle

    private func installLifecycleObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isSleeping = true
                    if self.pauseOnSleep && self.activeBtfoDeviceID != 0 {
                        self.disengage(reason: "system sleep")
                    } else {
                        self.recomputeState()
                    }
                }
            }
        )
        workspaceObservers.append(
            ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isSleeping = false
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    // Device IDs can change across sleep; the fresh scan re-engages if enabled.
                    self.refreshDevices()
                }
            }
        )

        let dnc = DistributedNotificationCenter.default()
        distributedObservers.append(
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isScreenLocked = true
                    if self.pauseOnScreenLock && self.activeBtfoDeviceID != 0 {
                        self.disengage(reason: "screen locked")
                    } else {
                        self.recomputeState()
                    }
                }
            }
        )
        distributedObservers.append(
            dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.isScreenLocked = false
                    self.isIdlePaused = false
                    self.refreshDevices()
                }
            }
        )
    }

    private func removeLifecycleObservers() {
        idleTimer?.invalidate()
        idleTimer = nil

        let ws = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            ws.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        let dnc = DistributedNotificationCenter.default()
        for observer in distributedObservers {
            dnc.removeObserver(observer)
        }
        distributedObservers.removeAll()
    }

    private func startIdleTimer() {
        idleTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkUserIdle()
            }
        }
        timer.tolerance = 5.0
        idleTimer = timer
    }

    private func checkUserIdle() {
        guard !isRecordingActive else { return }
        guard isEnabled, idleTimeout != .never else {
            if isIdlePaused {
                isIdlePaused = false
                refreshDevices()
            }
            return
        }

        let idleSeconds = currentUserIdleSeconds()
        let limitSeconds = Double(idleTimeout.rawValue * 60)

        if idleSeconds >= limitSeconds {
            guard activeBtfoDeviceID != 0 else { return }
            if deferReleaseWhilePlaying,
               let headset = selectedHeadset,
               headset.isOutputRunning {
                AirbandEventLog.shared.log("Idle timeout reached, deferring Stereo HFP release while audio is playing")
                return
            }
            isIdlePaused = true
            disengage(reason: "user idle \(idleTimeout.displayName)")
        } else if isIdlePaused && idleSeconds < 30.0 {
            AirbandEventLog.shared.log("User activity resumed; re-engaging High Stereo HFP")
            isIdlePaused = false
            refreshDevices()
        }
    }

    private func currentUserIdleSeconds() -> TimeInterval {
        let events: [CGEventType] = [
            .keyDown,
            .mouseMoved,
            .leftMouseDown,
            .rightMouseDown,
            .scrollWheel,
            .flagsChanged
        ]
        var minSeconds = TimeInterval.greatestFiniteMagnitude
        for type in events {
            let secs = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            if secs < minSeconds {
                minSeconds = secs
            }
        }
        return minSeconds == .greatestFiniteMagnitude ? 0 : minSeconds
    }
}

/// CoreAudio property listeners that trigger rescans. Confined to the controller's `discoveryQueue`,
/// since adding and removing listeners are blocking CoreAudio calls.
private final class DeviceListenerRegistry: @unchecked Sendable {
    private let hardware: BluetoothAudioHardwareProviding
    private let listenerQueue: DispatchQueue
    private let callbackLock = NSLock()
    private var changeHandler: (@Sendable () -> Void)?

    var onChange: (@Sendable () -> Void)? {
        get { callbackLock.withLock { changeHandler } }
        set { callbackLock.withLock { changeHandler = newValue } }
    }

    private var systemListeners: [CoreAudioListenerToken] = []
    private var deviceListeners: [CoreAudioListenerToken] = []
    private var observedOutputID: AudioDeviceID = 0
    private var observedInputID: AudioDeviceID = 0

    init(hardware: BluetoothAudioHardwareProviding, listenerQueue: DispatchQueue) {
        self.hardware = hardware
        self.listenerQueue = listenerQueue
    }

    func installSystemListeners() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        for sel in [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultInputDevice
        ] {
            if let token = addListener(objectID: sysObj, selector: sel) {
                systemListeners.append(token)
            }
        }
    }

    func observe(_ headset: BluetoothHeadsetDevice?) {
        let outID = headset?.outputDeviceID ?? 0
        let inID = headset?.inputDeviceID ?? 0
        if outID == observedOutputID && inID == observedInputID {
            return
        }

        deviceListeners.forEach { $0.invalidate() }
        deviceListeners.removeAll()
        observedOutputID = outID
        observedInputID = inID

        if outID != 0 {
            for sel in [
                BluetoothAudioProperty.currentAudioProfile,
                BluetoothAudioProperty.stereoHFPSupported,
                BluetoothAudioProperty.stereoHFPAllowed,
                BluetoothAudioProperty.stereoHFPEnabled,
                kAudioDevicePropertyNominalSampleRate,
                kAudioDevicePropertyDeviceIsRunningSomewhere,
                kAudioDevicePropertyDeviceIsAlive
            ] {
                if let token = addListener(objectID: outID, selector: sel) {
                    deviceListeners.append(token)
                }
            }
        }

        if inID != 0 && inID != outID,
           let token = addListener(objectID: inID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) {
            deviceListeners.append(token)
        }
    }

    private func addListener(objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> CoreAudioListenerToken? {
        let address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return hardware.addPropertyListener(objectID: objectID, address: address, queue: listenerQueue) { [weak self] in
            self?.onChange?()
        }
    }
}

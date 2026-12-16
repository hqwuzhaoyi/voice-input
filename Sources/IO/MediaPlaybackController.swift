import AppKit
import CoreAudio
import Darwin
import Foundation
import IOKit.hidsystem
import os

/// Explicit media transport command sent by `MediaPlaybackController`.
enum MediaPlaybackCommand: Equatable, Sendable {
    case pause
    case play
}

/// Abstracts system default output volume inspection, profile awareness & fenced adjustment.
protocol SystemOutputVolumeControlling: Sendable {
    func defaultOutputDeviceID() -> AudioDeviceID
    func currentOutputVolume(deviceID: AudioDeviceID) -> Float?
    @discardableResult
    func setOutputVolume(deviceID: AudioDeviceID, volume: Float) -> Bool
    func isDeviceAlive(deviceID: AudioDeviceID) -> Bool
    func currentAudioProfile(deviceID: AudioDeviceID) -> UInt32?
    @discardableResult
    func setOutputVolume(deviceID: AudioDeviceID, volume: Float, expectedProfile: UInt32?) -> Bool
    func beginMediaAttenuation(domain: OutputVolumeDomain, baseVolume: Float) -> VolumeAttenuationLease
    func updateMediaAttenuation(lease: VolumeAttenuationLease, isHardwareAttenuated: Bool)
    func releaseMediaAttenuation(token: VolumeFencingToken)
    @discardableResult
    func writeMediaVolume(token: VolumeFencingToken, domain: OutputVolumeDomain, volume: Float) -> Bool
    func observeAudioProfileChange(
        deviceID: AudioDeviceID,
        onChange: @escaping @Sendable () -> Void
    ) -> (@Sendable () -> Void)?
}

extension SystemOutputVolumeControlling {
    func isDeviceAlive(deviceID: AudioDeviceID) -> Bool {
        deviceID != 0
    }

    func currentAudioProfile(deviceID _: AudioDeviceID) -> UInt32? {
        nil
    }

    @discardableResult
    func setOutputVolume(deviceID: AudioDeviceID, volume: Float, expectedProfile: UInt32?) -> Bool {
        if let expectedProfile, currentAudioProfile(deviceID: deviceID) != expectedProfile {
            return false
        }
        return setOutputVolume(deviceID: deviceID, volume: volume)
    }

    func beginMediaAttenuation(domain: OutputVolumeDomain, baseVolume: Float) -> VolumeAttenuationLease {
        VolumeAttenuationLease(token: VolumeFencingToken(value: 0), domain: domain, baseVolume: baseVolume)
    }

    func updateMediaAttenuation(lease _: VolumeAttenuationLease, isHardwareAttenuated _: Bool) {}

    func releaseMediaAttenuation(token _: VolumeFencingToken) {}

    @discardableResult
    func writeMediaVolume(token _: VolumeFencingToken, domain: OutputVolumeDomain, volume: Float) -> Bool {
        setOutputVolume(deviceID: domain.deviceID, volume: volume, expectedProfile: domain.profile)
    }

    func observeAudioProfileChange(
        deviceID _: AudioDeviceID,
        onChange _: @escaping @Sendable () -> Void
    ) -> (@Sendable () -> Void)? {
        nil
    }
}

/// Bridges explicit `MRMediaRemoteSendCommand` (`kMRPlay` / `kMRPause`) calls without private linking.
private enum MediaRemoteBridge {
    private static let kMRPlay: UInt32 = 0
    private static let kMRPause: UInt32 = 1

    typealias SendCommandFn = @convention(c) (UInt32, CFDictionary?) -> Bool

    private static let sendCommandFn: SendCommandFn? = {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
            RTLD_NOW
        ),
        let symbol = dlsym(handle, "MRMediaRemoteSendCommand")
        else {
            return nil
        }
        return unsafeBitCast(symbol, to: SendCommandFn.self)
    }()

    static var isAvailable: Bool {
        sendCommandFn != nil
    }

    @discardableResult
    static func send(_ command: MediaPlaybackCommand) -> Bool {
        guard let sendCommandFn else { return false }
        let code: UInt32 = switch command {
        case .play: kMRPlay
        case .pause: kMRPause
        }
        return sendCommandFn(code, nil)
    }
}

/// A macOS process currently running active CoreAudio output.
struct ActiveAudioOutputProcess: Hashable, Sendable {
    let pid: pid_t
    let bundleID: String
    let isRunningInput: Bool

    init(pid: pid_t, bundleID: String, isRunningInput: Bool = false) {
        self.pid = pid
        self.bundleID = bundleID
        self.isRunningInput = isRunningInput
    }
}

/// Automatically pauses active media playback (podcasts, music, video) while dictation is recording
/// and resumes it cleanly after recording stops using CoreAudio process output detection, smooth
/// cosine output-volume fade-out / fade-in, and explicit MediaRemote `Pause` / `Play` commands.
actor MediaPlaybackController: MediaPlaybackControlling {
    private static let excludedBundleIDs: Set<String> = [
        // Self & macOS audio/voice daemons
        "com.shawn.voiceinput",
        "systemsoundserverd",
        "com.apple.controlcenter",
        "com.apple.sirincservice",
        "com.apple.assistantd",
        "com.apple.corespeech",
        "com.apple.mediaremoted",
        "com.apple.audiomxd",
        "com.apple.telephonyutilities",
        "com.apple.avconferenced",
        "com.apple.universalaccessd",
        "com.apple.accessibility.heard",
        "com.apple.replayd",
        "com.apple.notificationcenterui",
        "com.apple.coresimulator.simaudioprocessorservices.simaudioprocessorservice",
        "com.apple.springboard",
        "com.apple.cloudpaird",
        "com.apple.mediaanalysisd",
        "com.apple.cmio.continuitycaptureagent",
        // Calls, meetings & chat notifications
        "com.apple.facetime",
        "us.zoom.xos",
        "com.tencent.meeting",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.electron.lark",
        "com.bytedance.lark",
        "com.alibaba.dingtalkmac",
        "com.tinyspeck.slackmacgap",
        "com.tencent.xinwechat",
        "ru.keepcoder.telegram",
        "org.telegram.desktop",
        "com.hnc.discord"
    ]

    private struct VolumeSession: Sendable {
        let lease: VolumeAttenuationLease
        var isHardwareAttenuated: Bool
        var quietRestoreConfirmed: Bool
        var profileChangedDuringSession: Bool
        var userOverrodeVolume: Bool
        var reachedZeroDuringFadeOut: Bool
    }

    private let activeOutputProcessesProvider: @Sendable () -> [ActiveAudioOutputProcess]
    private let sendMediaCommand: @Sendable (MediaPlaybackCommand) -> Void
    private let volumeController: any SystemOutputVolumeControlling
    private let pauseConfirmationTimeoutMilliseconds: UInt64
    private let pausePollIntervalMilliseconds: UInt64
    private let pauseSettleDelayMilliseconds: UInt64
    private let fadeOutDurationMilliseconds: UInt64
    private let fadeOutSteps: Int
    private let postPauseDrainMilliseconds: UInt64
    private let postPlayWarmupMilliseconds: UInt64
    private let fadeInDurationMilliseconds: UInt64
    private let fadeInSteps: Int
    private let manualVolumeTolerance: Float
    private let minimumFadableVolume: Float
    private let profileRestoreTimeoutMilliseconds: UInt64
    private let profileSettleDelayMilliseconds: UInt64
    private let reconcileCheckDelaysMilliseconds: [UInt64]
    private let diagnosticLogger: @Sendable (String) -> Void
    private let selfPID: pid_t

    private let emergencyRestoreLock = OSAllocatedUnfairLock<VolumeAttenuationLease?>(initialState: nil)

    private var operationGeneration: UInt64 = 0
    private var didPauseMedia = false
    private var didSendPauseCommand = false
    private var isFadingIn = false
    private var isWaitingForProfileOnResume = false
    private var volumeSession: VolumeSession?
    private var pausedTargets: Set<ActiveAudioOutputProcess> = []
    private var fadeOutTask: Task<Void, Never>?
    private var postPauseRestoreTask: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?

    init(
        activeOutputProcessesProvider: @escaping @Sendable () -> [ActiveAudioOutputProcess] = {
            MediaPlaybackController.queryActiveOutputProcesses()
        },
        sendMediaCommand: @escaping @Sendable (MediaPlaybackCommand) -> Void = {
            MediaPlaybackController.sendSystemMediaCommand($0)
        },
        volumeController: any SystemOutputVolumeControlling = OutputVolumeArbiter(
            hardware: CoreAudioBluetoothHardware.shared
        ),
        pauseConfirmationTimeoutMilliseconds: UInt64 = 300,
        pausePollIntervalMilliseconds: UInt64 = 20,
        pauseSettleDelayMilliseconds: UInt64 = 80,
        fadeOutDurationMilliseconds: UInt64 = 160,
        fadeOutSteps: Int = 16,
        postPauseDrainMilliseconds: UInt64 = 140,
        postPlayWarmupMilliseconds: UInt64 = 45,
        fadeInDurationMilliseconds: UInt64 = 300,
        fadeInSteps: Int = 24,
        manualVolumeTolerance: Float = 0.10,
        minimumFadableVolume: Float = 0.015,
        profileRestoreTimeoutMilliseconds: UInt64 = 1500,
        profileSettleDelayMilliseconds: UInt64 = 60,
        reconcileCheckDelaysMilliseconds: [UInt64] = [60, 180, 450],
        diagnosticLogger: @escaping @Sendable (String) -> Void = { _ in },
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        self.activeOutputProcessesProvider = activeOutputProcessesProvider
        self.sendMediaCommand = sendMediaCommand
        self.volumeController = volumeController
        self.pauseConfirmationTimeoutMilliseconds = pauseConfirmationTimeoutMilliseconds
        self.pausePollIntervalMilliseconds = pausePollIntervalMilliseconds
        self.pauseSettleDelayMilliseconds = pauseSettleDelayMilliseconds
        self.fadeOutDurationMilliseconds = fadeOutDurationMilliseconds
        self.fadeOutSteps = fadeOutSteps
        self.postPauseDrainMilliseconds = postPauseDrainMilliseconds
        self.postPlayWarmupMilliseconds = postPlayWarmupMilliseconds
        self.fadeInDurationMilliseconds = fadeInDurationMilliseconds
        self.fadeInSteps = fadeInSteps
        self.manualVolumeTolerance = manualVolumeTolerance
        self.minimumFadableVolume = minimumFadableVolume
        self.profileRestoreTimeoutMilliseconds = profileRestoreTimeoutMilliseconds
        self.profileSettleDelayMilliseconds = profileSettleDelayMilliseconds
        self.reconcileCheckDelaysMilliseconds = reconcileCheckDelaysMilliseconds
        self.diagnosticLogger = diagnosticLogger
        self.selfPID = selfPID
    }

    nonisolated func shutdownSynchronously() {
        guard let lease = emergencyRestoreLock.withLock({ state -> VolumeAttenuationLease? in
            let current = state
            state = nil
            return current
        }) else {
            return
        }
        if volumeController.isDeviceAlive(deviceID: lease.domain.deviceID) {
            _ = volumeController.writeMediaVolume(
                token: lease.token,
                domain: lease.domain,
                volume: lease.baseVolume
            )
        }
        volumeController.releaseMediaAttenuation(token: lease.token)
    }

    func pauseIfPlaying(waitForSilence: Bool) async -> Bool {
        resumeTask?.cancel()
        resumeTask = nil
        postPauseRestoreTask?.cancel()
        postPauseRestoreTask = nil

        // Case A: Rapid back-to-back recording while already holding pause ownership (not mid-fade-in).
        if didPauseMedia && !isFadingIn {
            if isWaitingForProfileOnResume {
                operationGeneration &+= 1
                isWaitingForProfileOnResume = false
            }
            if waitForSilence, let existingFadeOut = fadeOutTask {
                await existingFadeOut.value
            }
            return false
        }

        // Case B: Rapid re-record started mid-fade-in — preserve the original target volume and fade back down.
        if isFadingIn {
            operationGeneration &+= 1
            let gen = operationGeneration
            isWaitingForProfileOnResume = false
            let existingSession = volumeSession
            let fallbackDeviceID = volumeController.defaultOutputDeviceID()
            let fallbackDomain = OutputVolumeDomain(
                deviceID: fallbackDeviceID,
                profile: fallbackDeviceID != 0 ? volumeController.currentAudioProfile(deviceID: fallbackDeviceID) : nil
            )
            let domain = existingSession?.lease.domain ?? fallbackDomain
            let preservedTarget = existingSession?.lease.baseVolume
            let currentLive = domain.deviceID != 0 ? volumeController.currentOutputVolume(deviceID: domain.deviceID) : nil

            isFadingIn = false
            didPauseMedia = true
            didSendPauseCommand = false

            if let target = preservedTarget,
               target >= minimumFadableVolume,
               fadeOutDurationMilliseconds > 0,
               domain.deviceID != 0 {
                let startVol = min(max(currentLive ?? target, 0.0), 1.0)
                let proportionalMs = max(
                    UInt64(30),
                    UInt64((Double(fadeOutDurationMilliseconds) * Double(startVol / max(target, 0.01))).rounded())
                )
                let lease = volumeController.beginMediaAttenuation(domain: domain, baseVolume: target)
                let profileChanged = existingSession?.profileChangedDuringSession ?? false
                volumeSession = VolumeSession(
                    lease: lease,
                    isHardwareAttenuated: true,
                    quietRestoreConfirmed: false,
                    profileChangedDuringSession: profileChanged,
                    userOverrodeVolume: false,
                    reachedZeroDuringFadeOut: false
                )
                syncEmergencyAndArbiterState()

                let task = Task<Void, Never> { [weak self] in
                    await self?.performFadeOutAndPause(
                        expectedGeneration: gen,
                        lease: lease,
                        startVolume: startVol,
                        durationMs: proportionalMs
                    )
                }
                fadeOutTask = task
                if waitForSilence {
                    await task.value
                }
            } else {
                clearVolumeSession()
                didSendPauseCommand = true
                sendMediaCommand(.pause)
                if waitForSilence {
                    await waitForCoreAudioSilenceOrTimeout(expectedGeneration: gen)
                }
            }
            return true
        }

        // Case C: Normal fresh start.
        let activeMedia = Self.filterPausableMediaProcesses(
            activeOutputProcessesProvider(),
            selfPID: selfPID
        )
        guard !activeMedia.isEmpty else {
            return false
        }

        fadeOutTask?.cancel()
        fadeOutTask = nil

        operationGeneration &+= 1
        let gen = operationGeneration
        isWaitingForProfileOnResume = false
        didPauseMedia = true
        didSendPauseCommand = false
        isFadingIn = false
        pausedTargets = Set(activeMedia)

        let deviceID = volumeController.defaultOutputDeviceID()
        let profile = deviceID != 0 ? volumeController.currentAudioProfile(deviceID: deviceID) : nil
        let initialVol = deviceID != 0 ? volumeController.currentOutputVolume(deviceID: deviceID) : nil

        if let initialVol,
           initialVol >= minimumFadableVolume,
           fadeOutDurationMilliseconds > 0,
           deviceID != 0 {
            let domain = OutputVolumeDomain(deviceID: deviceID, profile: profile)
            let lease = volumeController.beginMediaAttenuation(domain: domain, baseVolume: initialVol)
            volumeSession = VolumeSession(
                lease: lease,
                isHardwareAttenuated: true,
                quietRestoreConfirmed: false,
                profileChangedDuringSession: false,
                userOverrodeVolume: false,
                reachedZeroDuringFadeOut: false
            )
            syncEmergencyAndArbiterState()

            let fadeDurationMs = fadeOutDurationMilliseconds
            let task = Task<Void, Never> { [weak self] in
                await self?.performFadeOutAndPause(
                    expectedGeneration: gen,
                    lease: lease,
                    startVolume: initialVol,
                    durationMs: fadeDurationMs
                )
            }
            fadeOutTask = task
            if waitForSilence {
                await task.value
            }
            return true
        }

        // Fallback for fixed-volume output devices or near-zero volume: pause immediately.
        clearVolumeSession()
        didSendPauseCommand = true
        sendMediaCommand(.pause)

        if waitForSilence {
            await waitForCoreAudioSilenceOrTimeout(expectedGeneration: gen)
        }
        return true
    }

    func resumeIfPaused(afterDelayMilliseconds delayMs: UInt64) async {
        resumeTask?.cancel()
        resumeTask = nil
        fadeOutTask?.cancel()
        fadeOutTask = nil
        postPauseRestoreTask?.cancel()
        postPauseRestoreTask = nil
        isWaitingForProfileOnResume = false

        guard didPauseMedia || (volumeSession?.isHardwareAttenuated == true) else { return }

        operationGeneration &+= 1
        let gen = operationGeneration

        // Branch 1: Dictation was cancelled/stopped before `.pause` was ever sent — never send `.play`,
        // wait for the original Bluetooth profile if needed, then smoothly fade volume back up.
        if !didSendPauseCommand {
            didPauseMedia = false
            pausedTargets.removeAll()
            isFadingIn = false

            if let session = volumeSession,
               session.isHardwareAttenuated,
               !session.userOverrodeVolume,
               session.lease.domain.deviceID != 0 {
                let targetVol = session.lease.baseVolume
                if targetVol >= minimumFadableVolume, fadeInDurationMilliseconds > 0 {
                    isFadingIn = true
                    syncEmergencyAndArbiterState()
                    resumeTask = Task<Void, Never> { [weak self] in
                        await self?.performBranch1FadeIn(
                            expectedGeneration: gen,
                            lease: session.lease,
                            targetVolume: targetVol
                        )
                    }
                } else {
                    if volumeController.isDeviceAlive(deviceID: session.lease.domain.deviceID) {
                        _ = volumeController.writeMediaVolume(
                            token: session.lease.token,
                            domain: session.lease.domain,
                            volume: targetVol
                        )
                    }
                    clearVolumeSession()
                }
            } else {
                clearVolumeSession()
            }
            return
        }

        // Branch 2: `.pause` was sent — schedule play + fade-in resume.
        if delayMs == 0 {
            await performResumeIfStillPaused(expectedGeneration: gen)
            return
        }

        resumeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled else { return }
            await self?.performResumeIfStillPaused(expectedGeneration: gen)
        }
    }

    func cancelPendingResume() async {
        operationGeneration &+= 1
        isWaitingForProfileOnResume = false
        resumeTask?.cancel()
        resumeTask = nil
        fadeOutTask?.cancel()
        fadeOutTask = nil
        postPauseRestoreTask?.cancel()
        postPauseRestoreTask = nil

        if let session = volumeSession,
           session.isHardwareAttenuated,
           !session.userOverrodeVolume,
           session.lease.domain.deviceID != 0,
           volumeController.isDeviceAlive(deviceID: session.lease.domain.deviceID) {
            _ = volumeController.writeMediaVolume(
                token: session.lease.token,
                domain: session.lease.domain,
                volume: session.lease.baseVolume
            )
        }

        didPauseMedia = false
        didSendPauseCommand = false
        isFadingIn = false
        pausedTargets.removeAll()
        clearVolumeSession()
    }

    // MARK: - Fade Curves & Closed-Loop Verification

    private func syncEmergencyAndArbiterState() {
        if let session = volumeSession {
            volumeController.updateMediaAttenuation(
                lease: session.lease,
                isHardwareAttenuated: session.isHardwareAttenuated
            )
            emergencyRestoreLock.withLock {
                $0 = session.isHardwareAttenuated ? session.lease : nil
            }
        } else {
            emergencyRestoreLock.withLock { $0 = nil }
        }
    }

    private func clearVolumeSession() {
        if let token = volumeSession?.lease.token {
            volumeController.releaseMediaAttenuation(token: token)
        }
        volumeSession = nil
        emergencyRestoreLock.withLock { $0 = nil }
    }

    private func performFadeOutAndPause(
        expectedGeneration gen: UInt64,
        lease: VolumeAttenuationLease,
        startVolume: Float,
        durationMs: UInt64
    ) async {
        defer {
            if operationGeneration == gen {
                fadeOutTask = nil
            }
        }

        let steps = max(fadeOutSteps, 1)
        let stepMs = max(UInt64(1), durationMs / UInt64(steps))
        var minObservedLive = startVolume

        for step in 1...steps {
            guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }

            if let expectedProfile = lease.domain.profile,
               volumeController.currentAudioProfile(deviceID: lease.domain.deviceID) != expectedProfile {
                if volumeSession?.lease.token == lease.token {
                    volumeSession?.profileChangedDuringSession = true
                }
                diagnosticLogger(
                    "媒体淡出期间蓝牙模式变化，保留原音量 \(String(format: "%.2f", lease.baseVolume)) 待切回恢复"
                )
                break
            }

            if step > 1, let live = volumeController.currentOutputVolume(deviceID: lease.domain.deviceID) {
                if live > minObservedLive + manualVolumeTolerance,
                   live >= max(minimumFadableVolume, 0.12) {
                    if let expectedProfile = lease.domain.profile,
                       volumeController.currentAudioProfile(deviceID: lease.domain.deviceID) != expectedProfile {
                        if volumeSession?.lease.token == lease.token {
                            volumeSession?.profileChangedDuringSession = true
                        }
                        diagnosticLogger(
                            "媒体淡出期间蓝牙模式变化，保留原音量 \(String(format: "%.2f", lease.baseVolume)) 待切回恢复"
                        )
                    } else if volumeSession?.lease.token == lease.token {
                        volumeSession?.userOverrodeVolume = true
                        volumeSession?.isHardwareAttenuated = false
                        syncEmergencyAndArbiterState()
                    }
                    break
                }
                minObservedLive = min(minObservedLive, live)
            }

            let progress = Float(step) / Float(steps)
            let level: Float = (step == steps)
                ? 0.0
                : max(0.0, min(1.0, startVolume * 0.5 * (1.0 + cosf(Float.pi * progress))))
            let wrote = volumeController.writeMediaVolume(
                token: lease.token,
                domain: lease.domain,
                volume: level
            )
            if !wrote {
                if let expectedProfile = lease.domain.profile,
                   volumeController.currentAudioProfile(deviceID: lease.domain.deviceID) != expectedProfile {
                    if volumeSession?.lease.token == lease.token {
                        volumeSession?.profileChangedDuringSession = true
                    }
                    diagnosticLogger(
                        "媒体淡出写入命中蓝牙模式切换，保留原音量 \(String(format: "%.2f", lease.baseVolume)) 待切回恢复"
                    )
                    break
                }
            } else if step == steps, volumeSession?.lease.token == lease.token {
                volumeSession?.reachedZeroDuringFadeOut = true
            }

            if step < steps {
                try? await Task.sleep(for: .milliseconds(stepMs))
            }
        }

        guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }

        didSendPauseCommand = true
        sendMediaCommand(.pause)

        guard let session = volumeSession,
              session.lease.token == lease.token,
              !session.userOverrodeVolume,
              session.isHardwareAttenuated,
              !session.profileChangedDuringSession else {
            return
        }

        postPauseRestoreTask?.cancel()
        postPauseRestoreTask = Task<Void, Never> { [weak self] in
            await self?.drainAndQuietlyRestoreVolume(
                expectedGeneration: gen,
                lease: lease
            )
        }
    }

    private func drainAndQuietlyRestoreVolume(
        expectedGeneration gen: UInt64,
        lease: VolumeAttenuationLease
    ) async {
        defer {
            if operationGeneration == gen {
                postPauseRestoreTask = nil
            }
        }

        if postPauseDrainMilliseconds > 0 {
            let deadline = ProcessInfo.processInfo.systemUptime + Double(postPauseDrainMilliseconds) / 1000.0
            var currentActive = queryFilteredActiveProcesses()
            while !pausedTargets.isDisjoint(with: currentActive) {
                guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break }
                let stepMs = min(max(1, pausePollIntervalMilliseconds), UInt64(max(1.0, (remaining * 1000.0).rounded(.up))))
                try? await Task.sleep(for: .milliseconds(stepMs))
                guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }
                currentActive = queryFilteredActiveProcesses()
            }

            if pausedTargets.isDisjoint(with: currentActive) {
                let settleMs = min(UInt64(40), pauseSettleDelayMilliseconds)
                if settleMs > 0 {
                    try? await Task.sleep(for: .milliseconds(settleMs))
                }
            }
        }

        guard operationGeneration == gen,
              didPauseMedia,
              !Task.isCancelled,
              let session = volumeSession,
              session.lease.token == lease.token,
              !session.userOverrodeVolume,
              session.isHardwareAttenuated else {
            return
        }

        if let expectedProfile = lease.domain.profile,
           volumeController.currentAudioProfile(deviceID: lease.domain.deviceID) != expectedProfile {
            volumeSession?.profileChangedDuringSession = true
            diagnosticLogger(
                "媒体静默恢复已延后：蓝牙模式已切换，保留原音量 \(String(format: "%.2f", lease.baseVolume)) 待切回恢复"
            )
            return
        }

        guard volumeController.isDeviceAlive(deviceID: lease.domain.deviceID) else {
            return
        }

        if session.reachedZeroDuringFadeOut,
           let live = volumeController.currentOutputVolume(deviceID: lease.domain.deviceID),
           live > max(Float(0.15), manualVolumeTolerance) {
            volumeSession?.userOverrodeVolume = true
            volumeSession?.isHardwareAttenuated = false
            syncEmergencyAndArbiterState()
            return
        }

        let restored = volumeController.writeMediaVolume(
            token: lease.token,
            domain: lease.domain,
            volume: lease.baseVolume
        )
        if restored {
            volumeSession?.quietRestoreConfirmed = true
            volumeSession?.isHardwareAttenuated = false
            syncEmergencyAndArbiterState()
        } else {
            diagnosticLogger(
                "媒体暂停后静默恢复音量写入失败，保留原音量 \(String(format: "%.2f", lease.baseVolume)) 待恢复"
            )
        }
    }

    private func waitForCoreAudioSilenceOrTimeout(expectedGeneration gen: UInt64) async {
        let deadline = ProcessInfo.processInfo.systemUptime
            + Double(pauseConfirmationTimeoutMilliseconds) / 1000.0
        var currentActive = queryFilteredActiveProcesses()

        while !pausedTargets.isDisjoint(with: currentActive) {
            guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else {
                return
            }
            let remainingSeconds = deadline - ProcessInfo.processInfo.systemUptime
            if remainingSeconds <= 0 {
                break
            }
            let remainingMs = UInt64(max(1.0, (remainingSeconds * 1000.0).rounded(.up)))
            let stepMs = min(max(1, pausePollIntervalMilliseconds), remainingMs)
            try? await Task.sleep(for: .milliseconds(stepMs))
            guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else {
                return
            }
            currentActive = queryFilteredActiveProcesses()
        }

        // If the target stopped its CoreAudio output stream before the timeout, wait a brief settle
        // margin for Bluetooth/hardware buffers to drain. Players that keep an audio keep-alive
        // stream open (Chrome, Spotify, AVAudioPlayer, etc.) already had the timeout window to
        // silence audio — keep `didPauseMedia = true` so explicit `.play` still resumes them.
        if pausedTargets.isDisjoint(with: currentActive), pauseSettleDelayMilliseconds > 0 {
            let settleMs = pauseSettleDelayMilliseconds
            try? await Task.sleep(for: .milliseconds(settleMs))
        }
    }

    private func queryFilteredActiveProcesses() -> Set<ActiveAudioOutputProcess> {
        Set(
            Self.filterPausableMediaProcesses(
                activeOutputProcessesProvider(),
                selfPID: selfPID
            )
        )
    }

    private func performBranch1FadeIn(
        expectedGeneration gen: UInt64,
        lease: VolumeAttenuationLease,
        targetVolume: Float
    ) async {
        let deviceID = lease.domain.deviceID
        guard volumeController.isDeviceAlive(deviceID: deviceID) else {
            guard operationGeneration == gen else { return }
            resumeTask = nil
            isFadingIn = false
            clearVolumeSession()
            return
        }

        if let expectedProfile = lease.domain.profile,
           volumeController.currentAudioProfile(deviceID: deviceID) != expectedProfile {
            let settled = await waitForAudioProfile(
                deviceID: deviceID,
                expectedProfile: expectedProfile,
                timeoutMs: profileRestoreTimeoutMilliseconds,
                expectedGeneration: gen
            )
            guard operationGeneration == gen, !Task.isCancelled else { return }
            guard settled else {
                resumeTask = nil
                isFadingIn = false
                clearVolumeSession()
                return
            }
            if profileSettleDelayMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(profileSettleDelayMilliseconds))
                guard operationGeneration == gen, !Task.isCancelled else { return }
            }
        }

        let currentVol = volumeController.currentOutputVolume(deviceID: deviceID) ?? 0.0
        let ratio = Double(max(0.0, targetVolume - currentVol)) / Double(max(targetVolume, 0.01))
        let proportionalMs = max(UInt64(40), UInt64((Double(fadeInDurationMilliseconds) * ratio).rounded()))

        await performFadeInOnly(
            expectedGeneration: gen,
            lease: lease,
            startVolume: currentVol,
            durationMs: proportionalMs
        )
    }

    private func performResumeIfStillPaused(expectedGeneration gen: UInt64) async {
        guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }

        if let session = volumeSession {
            let savedDeviceID = session.lease.domain.deviceID
            guard volumeController.isDeviceAlive(deviceID: savedDeviceID) else {
                diagnosticLogger("原输出设备已断开，跳过音量恢复仅恢复播放")
                didPauseMedia = false
                didSendPauseCommand = false
                pausedTargets.removeAll()
                clearVolumeSession()
                sendMediaCommand(.play)
                return
            }

            let currentDefault = volumeController.defaultOutputDeviceID()
            if currentDefault != 0 && currentDefault != savedDeviceID {
                if session.isHardwareAttenuated && !session.userOverrodeVolume {
                    _ = volumeController.writeMediaVolume(
                        token: session.lease.token,
                        domain: session.lease.domain,
                        volume: session.lease.baseVolume
                    )
                }
                diagnosticLogger("录音期间默认输出设备已切换，跳过新设备淡入并恢复原设备音量")
                didPauseMedia = false
                didSendPauseCommand = false
                pausedTargets.removeAll()
                clearVolumeSession()
                sendMediaCommand(.play)
                return
            }

            if let expectedProfile = session.lease.domain.profile,
               volumeController.currentAudioProfile(deviceID: savedDeviceID) != expectedProfile {
                volumeSession?.profileChangedDuringSession = true
                isWaitingForProfileOnResume = true
                let settled = await waitForAudioProfile(
                    deviceID: savedDeviceID,
                    expectedProfile: expectedProfile,
                    timeoutMs: profileRestoreTimeoutMilliseconds,
                    expectedGeneration: gen
                )
                if operationGeneration == gen {
                    isWaitingForProfileOnResume = false
                }
                guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }

                if !settled {
                    diagnosticLogger("等待蓝牙切回原模式超时，跳过跨模式淡入仅恢复播放")
                    didPauseMedia = false
                    didSendPauseCommand = false
                    pausedTargets.removeAll()
                    clearVolumeSession()
                    sendMediaCommand(.play)
                    return
                }

                if profileSettleDelayMilliseconds > 0 {
                    try? await Task.sleep(for: .milliseconds(profileSettleDelayMilliseconds))
                    guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }
                }
            }
        }

        let currentSession = volumeSession
        let deviceID = currentSession?.lease.domain.deviceID ?? volumeController.defaultOutputDeviceID()
        let live = deviceID != 0 ? volumeController.currentOutputVolume(deviceID: deviceID) : nil

        let targetVolume: Float? = {
            if let session = currentSession {
                if session.userOverrodeVolume {
                    if !session.profileChangedDuringSession,
                       let live,
                       live >= max(minimumFadableVolume, 0.12) {
                        return nil
                    }
                    if session.lease.baseVolume >= minimumFadableVolume {
                        return session.lease.baseVolume
                    }
                    return nil
                }

                if session.isHardwareAttenuated
                    || !session.quietRestoreConfirmed
                    || session.profileChangedDuringSession {
                    return session.lease.baseVolume
                }

                if let live, live >= max(minimumFadableVolume, 0.12) {
                    if abs(live - session.lease.baseVolume) > manualVolumeTolerance {
                        return live
                    }
                    return session.lease.baseVolume
                }
                return session.lease.baseVolume
            }
            return live
        }()

        if let targetVolume,
           targetVolume >= minimumFadableVolume,
           fadeInDurationMilliseconds > 0,
           deviceID != 0 {
            let domain = currentSession?.lease.domain ?? OutputVolumeDomain(
                deviceID: deviceID,
                profile: volumeController.currentAudioProfile(deviceID: deviceID)
            )
            let fadeLease = volumeController.beginMediaAttenuation(domain: domain, baseVolume: targetVolume)
            volumeSession = VolumeSession(
                lease: fadeLease,
                isHardwareAttenuated: true,
                quietRestoreConfirmed: false,
                profileChangedDuringSession: currentSession?.profileChangedDuringSession ?? false,
                userOverrodeVolume: false,
                reachedZeroDuringFadeOut: false
            )
            syncEmergencyAndArbiterState()

            didPauseMedia = false
            didSendPauseCommand = false
            pausedTargets.removeAll()
            isFadingIn = true

            _ = volumeController.writeMediaVolume(token: fadeLease.token, domain: domain, volume: 0.0)
            sendMediaCommand(.play)

            if postPlayWarmupMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(postPlayWarmupMilliseconds))
                guard operationGeneration == gen, !Task.isCancelled else { return }
            }

            await performFadeInOnly(
                expectedGeneration: gen,
                lease: fadeLease,
                startVolume: 0.0,
                durationMs: fadeInDurationMilliseconds
            )
        } else {
            didPauseMedia = false
            didSendPauseCommand = false
            isFadingIn = false
            pausedTargets.removeAll()
            clearVolumeSession()
            sendMediaCommand(.play)
        }
    }

    private func waitForAudioProfile(
        deviceID: AudioDeviceID,
        expectedProfile: UInt32,
        timeoutMs: UInt64,
        expectedGeneration gen: UInt64
    ) async -> Bool {
        if volumeController.currentAudioProfile(deviceID: deviceID) == expectedProfile {
            return true
        }
        guard timeoutMs > 0 else { return false }

        let (events, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let cancelObserver = volumeController.observeAudioProfileChange(deviceID: deviceID) {
            continuation.yield(())
        }

        let pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled else { break }
                continuation.yield(())
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000.0
        let timeoutTask = Task {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64((remaining * 1_000_000_000).rounded(.up)))
            }
            continuation.finish()
        }

        defer {
            cancelObserver?()
            pollTask.cancel()
            timeoutTask.cancel()
            continuation.finish()
        }

        for await _ in events {
            guard operationGeneration == gen, !Task.isCancelled else { return false }
            if volumeController.currentAudioProfile(deviceID: deviceID) == expectedProfile {
                return true
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                return false
            }
        }

        guard operationGeneration == gen, !Task.isCancelled else { return false }
        return volumeController.currentAudioProfile(deviceID: deviceID) == expectedProfile
    }

    private func performFadeInOnly(
        expectedGeneration gen: UInt64,
        lease: VolumeAttenuationLease,
        startVolume: Float,
        durationMs: UInt64
    ) async {
        let targetVolume = lease.baseVolume
        let deviceID = lease.domain.deviceID
        let steps = max(fadeInSteps, 1)
        let stepMs = max(UInt64(1), durationMs / UInt64(steps))
        var lastWritten = startVolume
        var maxObservedLive = startVolume
        var consecutiveDownDrops = 0
        var lastWriteSucceeded = true

        for step in 1...steps {
            guard operationGeneration == gen, !Task.isCancelled else { return }

            if step > 1, let live = volumeController.currentOutputVolume(deviceID: deviceID) {
                let raisedAboveCurve = live > max(targetVolume, lastWritten) + manualVolumeTolerance
                let climbedMeaningfully = maxObservedLive >= startVolume + manualVolumeTolerance + 0.04
                let isStaleNearZeroDrop = live < max(minimumFadableVolume, 0.06)
                if climbedMeaningfully && !isStaleNearZeroDrop && live < maxObservedLive - manualVolumeTolerance {
                    consecutiveDownDrops += 1
                } else {
                    consecutiveDownDrops = 0
                }
                if raisedAboveCurve || consecutiveDownDrops >= 2 {
                    diagnosticLogger(
                        "检测到用户手动调整音量（当前=\(String(format: "%.2f", live))），终止自动淡入"
                    )
                    isFadingIn = false
                    clearVolumeSession()
                    return
                }
                if live <= lastWritten + manualVolumeTolerance {
                    maxObservedLive = max(maxObservedLive, live)
                }
            }

            let progress = Float(step) / Float(steps)
            let eased = 0.5 * (1.0 - cosf(Float.pi * progress))
            let level: Float = (step == steps)
                ? targetVolume
                : max(0.0, min(1.0, startVolume + (targetVolume - startVolume) * eased))
            lastWriteSucceeded = volumeController.writeMediaVolume(
                token: lease.token,
                domain: lease.domain,
                volume: level
            )
            lastWritten = level

            if step < steps {
                try? await Task.sleep(for: .milliseconds(stepMs))
            }
        }

        await reconcileTargetVolume(
            expectedGeneration: gen,
            lease: lease,
            lastWriteSucceeded: lastWriteSucceeded
        )

        guard operationGeneration == gen else { return }
        resumeTask = nil
        isFadingIn = false
        clearVolumeSession()
    }

    private func reconcileTargetVolume(
        expectedGeneration gen: UInt64,
        lease: VolumeAttenuationLease,
        lastWriteSucceeded: Bool
    ) async {
        guard lease.baseVolume >= minimumFadableVolume else { return }
        let shouldReconcile = !lastWriteSucceeded
            || fadeInDurationMilliseconds >= 100
            || postPlayWarmupMilliseconds > 0
            || lease.domain.profile != nil
        guard shouldReconcile else { return }

        var needsWrite = !lastWriteSucceeded
        var observedSettledAtTarget = false

        for delayMs in reconcileCheckDelaysMilliseconds {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard operationGeneration == gen, !Task.isCancelled else { return }
            guard volumeController.isDeviceAlive(deviceID: lease.domain.deviceID) else { return }

            if let expectedProfile = lease.domain.profile,
               volumeController.currentAudioProfile(deviceID: lease.domain.deviceID) != expectedProfile {
                continue
            }

            let live = volumeController.currentOutputVolume(deviceID: lease.domain.deviceID)
            if let live,
               abs(live - lease.baseVolume) <= manualVolumeTolerance,
               !needsWrite {
                observedSettledAtTarget = true
                if lease.domain.profile == nil {
                    return
                }
            } else if needsWrite
                || live == nil
                || (live ?? 0.0) < max(minimumFadableVolume, 0.08)
                || (!observedSettledAtTarget && (live ?? 0.0) < lease.baseVolume - manualVolumeTolerance) {
                let ok = volumeController.writeMediaVolume(
                    token: lease.token,
                    domain: lease.domain,
                    volume: lease.baseVolume
                )
                needsWrite = !ok
                diagnosticLogger(
                    "媒体恢复音量调和补写（目标=\(String(format: "%.2f", lease.baseVolume)), 当前=\(live.map { String(format: "%.2f", $0) } ?? "nil"), ok=\(ok)）"
                )
            } else if observedSettledAtTarget {
                return
            }
        }
    }

    // MARK: - Process Filtering & System Integration

    static func filterPausableMediaProcesses(
        _ processes: [ActiveAudioOutputProcess],
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> [ActiveAudioOutputProcess] {
        processes.filter { process in
            if process.pid == selfPID || process.isRunningInput {
                return false
            }
            let normalizedBundleID = process.bundleID
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !normalizedBundleID.isEmpty && excludedBundleIDs.contains(normalizedBundleID) {
                return false
            }
            return true
        }
    }

    private static func queryActiveOutputProcesses() -> [ActiveAudioOutputProcess] {
        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &listAddr,
            0,
            nil,
            &size
        ) == noErr, size >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var processObjects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &listAddr,
            0,
            nil,
            &size,
            &processObjects
        ) == noErr else {
            return []
        }

        var active: [ActiveAudioOutputProcess] = []
        active.reserveCapacity(4)

        for objectID in processObjects {
            var runningAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var isRunningOutput: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(objectID, &runningAddr, 0, nil, &runningSize, &isRunningOutput) == noErr,
                  isRunningOutput != 0
            else {
                continue
            }

            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            _ = AudioObjectGetPropertyData(objectID, &pidAddr, 0, nil, &pidSize, &pid)

            var bundleAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfBundleID: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let bundleID: String
            if AudioObjectGetPropertyData(objectID, &bundleAddr, 0, nil, &bundleSize, &cfBundleID) == noErr,
               let retained = cfBundleID?.takeRetainedValue() {
                bundleID = retained as String
            } else {
                bundleID = ""
            }

            var inputAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var isRunningInputRaw: UInt32 = 0
            var inputSize = UInt32(MemoryLayout<UInt32>.size)
            let isRunningInput = AudioObjectGetPropertyData(
                objectID,
                &inputAddr,
                0,
                nil,
                &inputSize,
                &isRunningInputRaw
            ) == noErr && isRunningInputRaw != 0

            active.append(
                ActiveAudioOutputProcess(
                    pid: pid,
                    bundleID: bundleID,
                    isRunningInput: isRunningInput
                )
            )
        }

        return active
    }

    private static func sendSystemMediaCommand(_ command: MediaPlaybackCommand) {
        if MediaRemoteBridge.isAvailable {
            MediaRemoteBridge.send(command)
            return
        }
        postSystemPlayPauseMediaKey()
    }

    private static func postSystemPlayPauseMediaKey() {
        autoreleasepool {
            for keyState in [0x0A, 0x0B] {
                let data1 = (Int(NX_KEYTYPE_PLAY) << 16) | (keyState << 8)
                let flags = NSEvent.ModifierFlags(rawValue: UInt(keyState) << 8)
                let event = NSEvent.otherEvent(
                    with: .systemDefined,
                    location: .zero,
                    modifierFlags: flags,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    subtype: 8,
                    data1: data1,
                    data2: -1
                )
                event?.cgEvent?.post(tap: .cghidEventTap)
            }
        }
    }
}

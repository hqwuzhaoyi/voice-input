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

/// Abstracts system default output volume inspection & adjustment for smooth fade-out / fade-in.
protocol SystemOutputVolumeControlling: Sendable {
    func defaultOutputDeviceID() -> AudioDeviceID
    func currentOutputVolume(deviceID: AudioDeviceID) -> Float?
    @discardableResult
    func setOutputVolume(deviceID: AudioDeviceID, volume: Float) -> Bool
}

struct CoreAudioSystemOutputVolumeController: SystemOutputVolumeControlling {
    func defaultOutputDeviceID() -> AudioDeviceID {
        CoreAudioBluetoothHardware.shared.defaultOutputDeviceID()
    }

    func currentOutputVolume(deviceID: AudioDeviceID) -> Float? {
        guard deviceID != 0 else { return nil }
        let hardware = CoreAudioBluetoothHardware.shared
        if hardware.hasSettableVolume(deviceID, element: kAudioObjectPropertyElementMain) {
            return hardware.getChannelVolume(deviceID, element: kAudioObjectPropertyElementMain)
                ?? hardware.getVirtualMainVolume(deviceID)
        }
        if hardware.hasSettableVolume(deviceID, element: 1),
           hardware.hasSettableVolume(deviceID, element: 2) {
            if let left = hardware.getChannelVolume(deviceID, element: 1),
               let right = hardware.getChannelVolume(deviceID, element: 2) {
                return (left + right) * 0.5
            }
            return hardware.getVirtualMainVolume(deviceID)
        }
        if hardware.hasSettableVirtualMainVolume(deviceID) {
            return hardware.getVirtualMainVolume(deviceID)
        }
        return nil
    }

    @discardableResult
    func setOutputVolume(deviceID: AudioDeviceID, volume: Float) -> Bool {
        SystemAudioVolume.setOutputVolume(
            hardware: CoreAudioBluetoothHardware.shared,
            deviceID: deviceID,
            volume: volume,
            expectedProfile: nil
        )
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
    private let selfPID: pid_t

    private let emergencyRestoreLock = OSAllocatedUnfairLock<(deviceID: AudioDeviceID, volume: Float)?>(initialState: nil)

    private var operationGeneration: UInt64 = 0
    private var didPauseMedia = false
    private var didSendPauseCommand = false
    private var isFadingIn = false
    private var isVolumeAttenuated = false
    private var savedOutputDeviceID: AudioDeviceID = 0
    private var savedRestoreVolume: Float?
    private var userOverrodeVolume = false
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
        volumeController: any SystemOutputVolumeControlling = CoreAudioSystemOutputVolumeController(),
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
        self.selfPID = selfPID
    }

    nonisolated func shutdownSynchronously() {
        guard let pending = emergencyRestoreLock.withLock({ state -> (deviceID: AudioDeviceID, volume: Float)? in
            let current = state
            state = nil
            return current
        }) else {
            return
        }
        _ = volumeController.setOutputVolume(deviceID: pending.deviceID, volume: pending.volume)
    }

    func pauseIfPlaying(waitForSilence: Bool) async -> Bool {
        resumeTask?.cancel()
        resumeTask = nil
        postPauseRestoreTask?.cancel()
        postPauseRestoreTask = nil

        // Case A: Rapid back-to-back recording while already holding pause ownership (not mid-fade-in).
        if didPauseMedia && !isFadingIn {
            if waitForSilence, let existingFadeOut = fadeOutTask {
                await existingFadeOut.value
            }
            return false
        }

        // Case B: Rapid re-record started mid-fade-in — preserve the original target volume and fade back down.
        if isFadingIn {
            operationGeneration &+= 1
            let gen = operationGeneration
            let deviceID = savedOutputDeviceID != 0 ? savedOutputDeviceID : volumeController.defaultOutputDeviceID()
            let preservedTarget = savedRestoreVolume
            let currentLive = deviceID != 0 ? volumeController.currentOutputVolume(deviceID: deviceID) : nil

            isFadingIn = false
            didPauseMedia = true
            didSendPauseCommand = false
            userOverrodeVolume = false

            if let target = preservedTarget,
               target >= minimumFadableVolume,
               fadeOutDurationMilliseconds > 0,
               deviceID != 0 {
                let startVol = min(max(currentLive ?? target, 0.0), 1.0)
                let proportionalMs = max(
                    UInt64(30),
                    UInt64((Double(fadeOutDurationMilliseconds) * Double(startVol / max(target, 0.01))).rounded())
                )
                savedOutputDeviceID = deviceID
                savedRestoreVolume = target
                isVolumeAttenuated = true
                emergencyRestoreLock.withLock { $0 = (deviceID, target) }

                let task = Task<Void, Never> { [weak self] in
                    await self?.performFadeOutAndPause(
                        expectedGeneration: gen,
                        deviceID: deviceID,
                        startVolume: startVol,
                        restoreVolume: target,
                        durationMs: proportionalMs
                    )
                }
                fadeOutTask = task
                if waitForSilence {
                    await task.value
                }
            } else {
                isVolumeAttenuated = false
                savedRestoreVolume = nil
                emergencyRestoreLock.withLock { $0 = nil }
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
        didPauseMedia = true
        didSendPauseCommand = false
        isFadingIn = false
        userOverrodeVolume = false
        pausedTargets = Set(activeMedia)

        let deviceID = volumeController.defaultOutputDeviceID()
        let initialVol = volumeController.currentOutputVolume(deviceID: deviceID)

        if let initialVol,
           initialVol >= minimumFadableVolume,
           fadeOutDurationMilliseconds > 0,
           deviceID != 0 {
            savedOutputDeviceID = deviceID
            savedRestoreVolume = initialVol
            isVolumeAttenuated = true
            emergencyRestoreLock.withLock { $0 = (deviceID, initialVol) }

            let fadeDurationMs = fadeOutDurationMilliseconds
            let task = Task<Void, Never> { [weak self] in
                await self?.performFadeOutAndPause(
                    expectedGeneration: gen,
                    deviceID: deviceID,
                    startVolume: initialVol,
                    restoreVolume: initialVol,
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
        savedOutputDeviceID = 0
        savedRestoreVolume = nil
        isVolumeAttenuated = false
        emergencyRestoreLock.withLock { $0 = nil }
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

        guard didPauseMedia || isVolumeAttenuated else { return }

        operationGeneration &+= 1
        let gen = operationGeneration

        // Branch 1: Dictation was cancelled/stopped before `.pause` was ever sent — never send `.play`,
        // just smoothly fade volume back up to the saved level.
        if !didSendPauseCommand {
            didPauseMedia = false
            pausedTargets.removeAll()
            isFadingIn = false

            if isVolumeAttenuated,
               let restoreVol = savedRestoreVolume,
               !userOverrodeVolume,
               savedOutputDeviceID != 0 {
                let deviceID = savedOutputDeviceID
                let currentVol = volumeController.currentOutputVolume(deviceID: deviceID) ?? 0.0
                let ratio = Double(max(0.0, restoreVol - currentVol)) / Double(max(restoreVol, 0.01))
                let proportionalMs = max(UInt64(40), UInt64((Double(fadeInDurationMilliseconds) * ratio).rounded()))

                isFadingIn = true
                emergencyRestoreLock.withLock { $0 = (deviceID, restoreVol) }
                resumeTask = Task<Void, Never> { [weak self] in
                    await self?.performFadeInOnly(
                        expectedGeneration: gen,
                        deviceID: deviceID,
                        startVolume: currentVol,
                        targetVolume: restoreVol,
                        durationMs: proportionalMs
                    )
                }
            } else {
                isVolumeAttenuated = false
                savedRestoreVolume = nil
                savedOutputDeviceID = 0
                userOverrodeVolume = false
                emergencyRestoreLock.withLock { $0 = nil }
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
        resumeTask?.cancel()
        resumeTask = nil
        fadeOutTask?.cancel()
        fadeOutTask = nil
        postPauseRestoreTask?.cancel()
        postPauseRestoreTask = nil

        if isVolumeAttenuated, !userOverrodeVolume,
           let restoreVol = savedRestoreVolume,
           savedOutputDeviceID != 0 {
            _ = volumeController.setOutputVolume(deviceID: savedOutputDeviceID, volume: restoreVol)
        }

        didPauseMedia = false
        didSendPauseCommand = false
        isFadingIn = false
        isVolumeAttenuated = false
        savedOutputDeviceID = 0
        savedRestoreVolume = nil
        userOverrodeVolume = false
        pausedTargets.removeAll()
        emergencyRestoreLock.withLock { $0 = nil }
    }

    // MARK: - Fade Curves & Closed-Loop Verification

    private func performFadeOutAndPause(
        expectedGeneration gen: UInt64,
        deviceID: AudioDeviceID,
        startVolume: Float,
        restoreVolume: Float,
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

            if step > 1, let live = volumeController.currentOutputVolume(deviceID: deviceID) {
                if live > minObservedLive + manualVolumeTolerance,
                   live >= max(minimumFadableVolume, 0.12) {
                    userOverrodeVolume = true
                    isVolumeAttenuated = false
                    emergencyRestoreLock.withLock { $0 = nil }
                    break
                }
                minObservedLive = min(minObservedLive, live)
            }

            let progress = Float(step) / Float(steps)
            let level: Float = (step == steps)
                ? 0.0
                : max(0.0, min(1.0, startVolume * 0.5 * (1.0 + cosf(Float.pi * progress))))
            _ = volumeController.setOutputVolume(deviceID: deviceID, volume: level)

            if step < steps {
                try? await Task.sleep(for: .milliseconds(stepMs))
            }
        }

        guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }

        didSendPauseCommand = true
        sendMediaCommand(.pause)

        guard !userOverrodeVolume, isVolumeAttenuated else { return }

        postPauseRestoreTask?.cancel()
        postPauseRestoreTask = Task<Void, Never> { [weak self] in
            await self?.drainAndQuietlyRestoreVolume(
                expectedGeneration: gen,
                deviceID: deviceID,
                restoreVolume: restoreVolume
            )
        }
    }

    private func drainAndQuietlyRestoreVolume(
        expectedGeneration gen: UInt64,
        deviceID: AudioDeviceID,
        restoreVolume: Float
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
              !userOverrodeVolume,
              isVolumeAttenuated,
              !Task.isCancelled else {
            return
        }

        if let live = volumeController.currentOutputVolume(deviceID: deviceID),
           live > max(Float(0.15), manualVolumeTolerance) {
            userOverrodeVolume = true
            isVolumeAttenuated = false
            emergencyRestoreLock.withLock { $0 = nil }
            return
        }

        _ = volumeController.setOutputVolume(deviceID: deviceID, volume: restoreVolume)
        isVolumeAttenuated = false
        emergencyRestoreLock.withLock { $0 = nil }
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

    private func performResumeIfStillPaused(expectedGeneration gen: UInt64) async {
        guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else { return }

        let deviceID = (isVolumeAttenuated && savedOutputDeviceID != 0)
            ? savedOutputDeviceID
            : volumeController.defaultOutputDeviceID()

        let targetVolume: Float? = {
            let live = deviceID != 0 ? volumeController.currentOutputVolume(deviceID: deviceID) : nil
            if userOverrodeVolume {
                // Only defer to the user's manual level if the output is actually audible;
                // if hardware readback is stranded near zero, recover using the saved level.
                if let live, live >= max(minimumFadableVolume, 0.12) {
                    return nil
                }
                if let fallback = savedRestoreVolume, fallback >= minimumFadableVolume {
                    return fallback
                }
                return nil
            }
            if isVolumeAttenuated, let preserved = savedRestoreVolume {
                return preserved
            }
            if let live, live >= max(minimumFadableVolume, 0.08) {
                return live
            }
            if let fallback = savedRestoreVolume, fallback >= minimumFadableVolume {
                return fallback
            }
            return live
        }()

        if let targetVolume,
           targetVolume >= minimumFadableVolume,
           fadeInDurationMilliseconds > 0,
           deviceID != 0 {
            didPauseMedia = false
            didSendPauseCommand = false
            pausedTargets.removeAll()
            isFadingIn = true
            isVolumeAttenuated = true
            savedOutputDeviceID = deviceID
            savedRestoreVolume = targetVolume
            emergencyRestoreLock.withLock { $0 = (deviceID, targetVolume) }

            _ = volumeController.setOutputVolume(deviceID: deviceID, volume: 0.0)
            sendMediaCommand(.play)

            if postPlayWarmupMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(postPlayWarmupMilliseconds))
                guard operationGeneration == gen, !Task.isCancelled else { return }
            }

            // Re-assert 0.0 right before starting fade-in? Keep existing behavior,
            // AND notice: when userOverrodeVolume was stale-flagged near zero and we recovered above,
            // reset userOverrodeVolume = false so fade-in completion runs cleanly.
            userOverrodeVolume = false
            await performFadeInOnly(
                expectedGeneration: gen,
                deviceID: deviceID,
                startVolume: 0.0,
                targetVolume: targetVolume,
                durationMs: fadeInDurationMilliseconds
            )
        } else {
            didPauseMedia = false
            didSendPauseCommand = false
            isFadingIn = false
            isVolumeAttenuated = false
            savedOutputDeviceID = 0
            savedRestoreVolume = nil
            userOverrodeVolume = false
            pausedTargets.removeAll()
            emergencyRestoreLock.withLock { $0 = nil }
            sendMediaCommand(.play)
        }
    }

    private func performFadeInOnly(
        expectedGeneration gen: UInt64,
        deviceID: AudioDeviceID,
        startVolume: Float,
        targetVolume: Float,
        durationMs: UInt64
    ) async {
        let steps = max(fadeInSteps, 1)
        let stepMs = max(UInt64(1), durationMs / UInt64(steps))
        var lastWritten = startVolume
        var maxObservedLive = startVolume

        for step in 1...steps {
            guard operationGeneration == gen, !Task.isCancelled else { return }

            if step > 1, let live = volumeController.currentOutputVolume(deviceID: deviceID) {
                let raisedAboveCurve = live > max(targetVolume, lastWritten) + manualVolumeTolerance
                let climbedMeaningfully = maxObservedLive >= startVolume + manualVolumeTolerance + 0.04
                let turnedDownManually = climbedMeaningfully && live < maxObservedLive - manualVolumeTolerance
                if raisedAboveCurve || turnedDownManually {
                    userOverrodeVolume = true
                    isFadingIn = false
                    isVolumeAttenuated = false
                    savedRestoreVolume = nil
                    emergencyRestoreLock.withLock { $0 = nil }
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
            _ = volumeController.setOutputVolume(deviceID: deviceID, volume: level)
            lastWritten = level

            if step < steps {
                try? await Task.sleep(for: .milliseconds(stepMs))
            }
        }

        if operationGeneration == gen,
           !Task.isCancelled,
           targetVolume >= 0.10,
           fadeInDurationMilliseconds >= 100 || postPlayWarmupMilliseconds > 0 {
            try? await Task.sleep(for: .milliseconds(60))
            if operationGeneration == gen,
               !Task.isCancelled,
               let live = volumeController.currentOutputVolume(deviceID: deviceID),
               live < minimumFadableVolume {
                _ = volumeController.setOutputVolume(deviceID: deviceID, volume: targetVolume)
            }
        }

        guard operationGeneration == gen else { return }
        resumeTask = nil
        isFadingIn = false
        isVolumeAttenuated = false
        savedOutputDeviceID = 0
        savedRestoreVolume = nil
        userOverrodeVolume = false
        emergencyRestoreLock.withLock { $0 = nil }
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

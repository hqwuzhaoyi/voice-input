import AppKit
import CoreAudio
import Foundation
import IOKit.hidsystem

/// A macOS process currently running active CoreAudio output.
struct ActiveAudioOutputProcess: Hashable, Sendable {
    let pid: pid_t
    let bundleID: String
}

/// Automatically pauses active media playback (podcasts, music, video) while dictation is recording
/// and resumes it cleanly after recording stops using CoreAudio process output detection and the
/// system Play/Pause media key in a closed loop.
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
    private let sendPlayPauseCommand: @Sendable () -> Void
    private let pauseConfirmationTimeoutMilliseconds: UInt64
    private let pausePollIntervalMilliseconds: UInt64
    private let pauseSettleDelayMilliseconds: UInt64
    private let selfPID: pid_t

    private var operationGeneration: UInt64 = 0
    private var didPauseMedia = false
    private var pausedTargets: Set<ActiveAudioOutputProcess> = []
    private var resumeTask: Task<Void, Never>?

    init(
        activeOutputProcessesProvider: @escaping @Sendable () -> [ActiveAudioOutputProcess] = {
            MediaPlaybackController.queryActiveOutputProcesses()
        },
        sendPlayPauseCommand: @escaping @Sendable () -> Void = {
            MediaPlaybackController.postSystemPlayPauseMediaKey()
        },
        pauseConfirmationTimeoutMilliseconds: UInt64 = 500,
        pausePollIntervalMilliseconds: UInt64 = 20,
        pauseSettleDelayMilliseconds: UInt64 = 80,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        self.activeOutputProcessesProvider = activeOutputProcessesProvider
        self.sendPlayPauseCommand = sendPlayPauseCommand
        self.pauseConfirmationTimeoutMilliseconds = pauseConfirmationTimeoutMilliseconds
        self.pausePollIntervalMilliseconds = pausePollIntervalMilliseconds
        self.pauseSettleDelayMilliseconds = pauseSettleDelayMilliseconds
        self.selfPID = selfPID
    }

    func pauseIfPlaying() async -> Bool {
        resumeTask?.cancel()
        resumeTask = nil

        // Preserve pause ownership across rapid back-to-back recordings within the resume delay window.
        if didPauseMedia {
            return false
        }

        let activeMedia = Self.filterPausableMediaProcesses(
            activeOutputProcessesProvider(),
            selfPID: selfPID
        )
        guard !activeMedia.isEmpty else {
            return false
        }

        operationGeneration &+= 1
        let gen = operationGeneration
        didPauseMedia = true
        pausedTargets = Set(activeMedia)
        sendPlayPauseCommand()

        let deadline = ProcessInfo.processInfo.systemUptime
            + Double(pauseConfirmationTimeoutMilliseconds) / 1000.0
        var currentActive = queryFilteredActiveProcesses()

        while !pausedTargets.isDisjoint(with: currentActive) {
            guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else {
                return false
            }
            let remainingSeconds = deadline - ProcessInfo.processInfo.systemUptime
            if remainingSeconds <= 0 {
                break
            }
            let remainingMs = UInt64(max(1.0, (remainingSeconds * 1000.0).rounded(.up)))
            let stepMs = min(max(1, pausePollIntervalMilliseconds), remainingMs)
            try? await Task.sleep(for: .milliseconds(stepMs))
            guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else {
                return false
            }
            currentActive = queryFilteredActiveProcesses()
        }

        // If every target process is still outputting audio, the active app ignored Play/Pause
        // (for instance a web video call or non-media player). Clear ownership so we never fire a
        // spurious Play/Pause key when dictation ends.
        if !pausedTargets.isEmpty && pausedTargets.isSubset(of: currentActive) {
            didPauseMedia = false
            pausedTargets.removeAll()
            return false
        }

        // Wait a short Bluetooth/hardware buffer-drain margin so playback fully goes silent
        // before microphone capture / HFP switching begins.
        if pauseSettleDelayMilliseconds > 0 {
            let settleMs = pauseSettleDelayMilliseconds
            try? await Task.sleep(for: .milliseconds(settleMs))
            guard operationGeneration == gen, didPauseMedia, !Task.isCancelled else {
                return false
            }
        }

        return true
    }

    func resumeIfPaused(afterDelayMilliseconds delayMs: UInt64) async {
        resumeTask?.cancel()
        resumeTask = nil

        guard didPauseMedia else { return }

        operationGeneration &+= 1
        let gen = operationGeneration

        if delayMs == 0 {
            performResumeIfStillPaused(expectedGeneration: gen)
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
        didPauseMedia = false
        pausedTargets.removeAll()
    }

    // MARK: - Closed-Loop Verification

    private func queryFilteredActiveProcesses() -> Set<ActiveAudioOutputProcess> {
        Set(
            Self.filterPausableMediaProcesses(
                activeOutputProcessesProvider(),
                selfPID: selfPID
            )
        )
    }

    private func performResumeIfStillPaused(expectedGeneration: UInt64) {
        guard operationGeneration == expectedGeneration, didPauseMedia else { return }
        resumeTask = nil
        didPauseMedia = false
        pausedTargets.removeAll()

        let currentActive = Self.filterPausableMediaProcesses(
            activeOutputProcessesProvider(),
            selfPID: selfPID
        )
        // Only send Play/Pause if media has remained paused (the user did not manually resume playback).
        if currentActive.isEmpty {
            sendPlayPauseCommand()
        }
    }

    // MARK: - Process Filtering & System Integration

    static func filterPausableMediaProcesses(
        _ processes: [ActiveAudioOutputProcess],
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> [ActiveAudioOutputProcess] {
        processes.filter { process in
            if process.pid == selfPID {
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

            active.append(ActiveAudioOutputProcess(pid: pid, bundleID: bundleID))
        }

        return active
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

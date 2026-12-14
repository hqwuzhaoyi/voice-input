import CoreAudio
import Foundation
import os
import XCTest
@testable import VoiceInput

final class MediaPlaybackControllerTests: XCTestCase {
    private let fixedVolume = MockSystemOutputVolumeController(initialVolume: nil)

    func testPausesPlayingMediaAndResumesAfterDelayWhenStillPaused() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 501, bundleID: "com.apple.podcasts")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    activeState.withLock { $0 = [] }
                }
            },
            volumeController: fixedVolume,
            pauseConfirmationTimeoutMilliseconds: 100,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertTrue(didPause)
        XCTAssertEqual(commands.withLock { $0 }, [.pause])

        await controller.resumeIfPaused(afterDelayMilliseconds: 25)
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
    }

    func testDoesNothingWhenNoMediaIsPlaying() async throws {
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { [] },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
            },
            volumeController: fixedVolume,
            pauseConfirmationTimeoutMilliseconds: 50,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertFalse(didPause)
        await controller.resumeIfPaused(afterDelayMilliseconds: 10)
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(commands.withLock { $0 }, [])
    }

    func testExcludesSelfSystemSoundsAndVoiceCallApps() async throws {
        let activeProcesses = [
            ActiveAudioOutputProcess(pid: 100, bundleID: "com.shawn.voiceinput"),
            ActiveAudioOutputProcess(pid: 101, bundleID: "systemsoundserverd"),
            ActiveAudioOutputProcess(pid: 102, bundleID: "us.zoom.xos"),
            ActiveAudioOutputProcess(pid: 103, bundleID: "com.apple.FaceTime"),
            ActiveAudioOutputProcess(pid: 104, bundleID: "com.tencent.meeting"),
            ActiveAudioOutputProcess(pid: 105, bundleID: "com.tencent.xinWeChat"),
            ActiveAudioOutputProcess(pid: 106, bundleID: "com.apple.avconferenced"),
            ActiveAudioOutputProcess(pid: 107, bundleID: "com.apple.cloudpaird"),
            ActiveAudioOutputProcess(pid: 108, bundleID: "com.apple.springboard")
        ]
        XCTAssertTrue(
            MediaPlaybackController.filterPausableMediaProcesses(activeProcesses, selfPID: 100).isEmpty
        )

        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeProcesses },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
            },
            volumeController: fixedVolume,
            pauseConfirmationTimeoutMilliseconds: 50,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertFalse(didPause)
        XCTAssertEqual(commands.withLock { $0 }, [])
    }

    func testExcludesProcessesUsingMicrophoneSuchAsBrowserVoiceCalls() async throws {
        let activeProcesses = [
            ActiveAudioOutputProcess(pid: 601, bundleID: "com.google.Chrome.helper", isRunningInput: true)
        ]
        XCTAssertTrue(
            MediaPlaybackController.filterPausableMediaProcesses(activeProcesses, selfPID: 100).isEmpty
        )

        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeProcesses },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
            },
            volumeController: fixedVolume,
            pauseConfirmationTimeoutMilliseconds: 50,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertFalse(didPause)
        XCTAssertEqual(commands.withLock { $0 }, [])
    }

    func testResumesPlayerEvenWhenCoreAudioOutputStreamStaysAliveWhilePaused() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 601, bundleID: "com.google.Chrome.helper")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                // Intentionally keep `isRunningOutput` active (silent keep-alive stream like Chrome/Spotify/AVAudioPlayer)
                commands.withLock { $0.append(command) }
            },
            volumeController: fixedVolume,
            pauseConfirmationTimeoutMilliseconds: 40,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertTrue(didPause, "Keep-alive players must retain pause ownership after waiting out the fade window")
        XCTAssertEqual(commands.withLock { $0 }, [.pause])

        await controller.resumeIfPaused(afterDelayMilliseconds: 15)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
    }

    func testIdempotentPlayOnResumeEvenIfPlaybackAlreadyActive() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 701, bundleID: "com.spotify.client")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    activeState.withLock { $0 = [] }
                }
            },
            volumeController: fixedVolume,
            pauseConfirmationTimeoutMilliseconds: 100,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertTrue(didPause)

        // User manually presses play during dictation; explicit `.play` is idempotent and non-destructive.
        activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 701, bundleID: "com.spotify.client")] }

        await controller.resumeIfPaused(afterDelayMilliseconds: 10)
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
    }

    func testRapidBackToBackRecordingsCancelPendingResumeWithoutDoubleToggling() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 801, bundleID: "com.apple.Music")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    activeState.withLock { $0 = [] }
                } else {
                    activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 801, bundleID: "com.apple.Music")] }
                }
            },
            volumeController: fixedVolume,
            pauseConfirmationTimeoutMilliseconds: 100,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        // Recording 1 pauses playback
        let firstPause = await controller.pauseIfPlaying()
        XCTAssertTrue(firstPause)
        await controller.resumeIfPaused(afterDelayMilliseconds: 80)

        // Recording 2 starts within the 80ms resume delay window
        try await Task.sleep(for: .milliseconds(20))
        let secondPause = await controller.pauseIfPlaying()
        XCTAssertFalse(secondPause)
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(commands.withLock { $0 }, [.pause], "Pending resume from recording 1 must stay cancelled")

        // Recording 2 finishes and resumes once cleanly
        await controller.resumeIfPaused(afterDelayMilliseconds: 15)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
    }

    func testPauseIfPlayingWaitsUntilAudioOutputStopsAndSettlesBeforeReturning() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 901, bundleID: "com.apple.podcasts")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    Task {
                        try? await Task.sleep(for: .milliseconds(50))
                        activeState.withLock { $0 = [] }
                    }
                }
            },
            volumeController: fixedVolume,
            pauseConfirmationTimeoutMilliseconds: 300,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 30,
            selfPID: 100
        )

        let startedAt = ProcessInfo.processInfo.systemUptime
        let didPause = await controller.pauseIfPlaying()
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt

        XCTAssertTrue(didPause)
        XCTAssertEqual(commands.withLock { $0 }, [.pause])
        XCTAssertTrue(activeState.withLock { $0 }.isEmpty)
        XCTAssertGreaterThanOrEqual(elapsed, 0.065)
        XCTAssertLessThan(elapsed, 0.25)
    }

    // MARK: - Smooth Fade-Out / Fade-In Tests

    func testFadeOutBeforePauseAndFadeInAfterResume() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 501, bundleID: "com.spotify.client")
        ])
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.6)
        volumeMock.onSetVolume = { volume in
            events.withLock { $0.append(String(format: "vol:%.3f", volume)) }
        }

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                events.withLock { $0.append("cmd:\(command == .pause ? "pause" : "play")") }
                if command == .pause {
                    activeState.withLock { $0 = [] }
                } else {
                    activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 501, bundleID: "com.spotify.client")] }
                }
            },
            volumeController: volumeMock,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 10,
            fadeOutDurationMilliseconds: 40,
            fadeOutSteps: 4,
            postPauseDrainMilliseconds: 20,
            postPlayWarmupMilliseconds: 10,
            fadeInDurationMilliseconds: 40,
            fadeInSteps: 4,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: true)
        XCTAssertTrue(didPause)

        // Wait for post-pause drain & quiet restore
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(volumeMock.currentVolume ?? -1, 0.6, accuracy: 0.001)

        await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(volumeMock.currentVolume ?? -1, 0.6, accuracy: 0.001)

        let log = events.withLock { $0 }
        let pauseIdx = try XCTUnwrap(log.firstIndex(of: "cmd:pause"))
        let playIdx = try XCTUnwrap(log.firstIndex(of: "cmd:play"))
        XCTAssertGreaterThan(pauseIdx, 0, "Volume must fade down before .pause is sent")
        XCTAssertEqual(log[pauseIdx - 1], "vol:0.000", "Volume must hit 0.000 right before .pause")
        XCTAssertEqual(log[playIdx - 1], "vol:0.000", "Volume must be reset to 0.000 right before .play")
        XCTAssertEqual(log.last, "vol:0.600", "Volume must fade all the way back to initial level")

        let fadeOutWrites = volumeMock.writtenVolumes.prefix(4)
        XCTAssertTrue(zip(fadeOutWrites, fadeOutWrites.dropFirst()).allSatisfy { $0 >= $1 })
        let fadeInWrites = Array(volumeMock.writtenVolumes.suffix(5))
        XCTAssertEqual(fadeInWrites.first ?? -1, 0.0, accuracy: 0.001)
        XCTAssertTrue(zip(fadeInWrites, fadeInWrites.dropFirst()).allSatisfy { $0 <= $1 })
    }

    func testPauseIfPlayingNonBlockingReturnsImmediatelyWhileFadeRunsInBackground() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 502, bundleID: "com.spotify.client")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.5)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
            },
            volumeController: volumeMock,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            fadeOutDurationMilliseconds: 120,
            fadeOutSteps: 6,
            postPauseDrainMilliseconds: 20,
            postPlayWarmupMilliseconds: 10,
            fadeInDurationMilliseconds: 40,
            fadeInSteps: 4,
            selfPID: 100
        )

        let startedAt = ProcessInfo.processInfo.systemUptime
        let didPause = await controller.pauseIfPlaying(waitForSilence: false)
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt

        XCTAssertTrue(didPause)
        XCTAssertLessThan(elapsed, 0.04, "Non-blocking pauseIfPlaying must return immediately")
        XCTAssertEqual(commands.withLock { $0 }, [], ".pause should fire after the background fade completes")

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(commands.withLock { $0 }, [.pause])
        XCTAssertEqual(volumeMock.currentVolume ?? -1, 0.5, accuracy: 0.001)
    }

    func testResumeMidFadeOutCancelsPauseAndRestoresVolume() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 503, bundleID: "com.spotify.client")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.7)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
            },
            volumeController: volumeMock,
            fadeOutDurationMilliseconds: 140,
            fadeOutSteps: 7,
            postPauseDrainMilliseconds: 20,
            postPlayWarmupMilliseconds: 10,
            fadeInDurationMilliseconds: 45,
            fadeInSteps: 3,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: false)
        XCTAssertTrue(didPause)

        try await Task.sleep(for: .milliseconds(50))
        await controller.resumeIfPaused(afterDelayMilliseconds: 0)

        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(commands.withLock { $0 }, [], "Cancelling mid-fade-out must send neither .pause nor .play")
        XCTAssertEqual(volumeMock.currentVolume ?? -1, 0.7, accuracy: 0.001)
    }

    func testRapidRecordingMidFadeInPreservesOriginalTargetVolume() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 504, bundleID: "com.apple.Music")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.8)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    activeState.withLock { $0 = [] }
                } else {
                    activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 504, bundleID: "com.apple.Music")] }
                }
            },
            volumeController: volumeMock,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 40,
            fadeOutSteps: 4,
            postPauseDrainMilliseconds: 15,
            postPlayWarmupMilliseconds: 10,
            fadeInDurationMilliseconds: 160,
            fadeInSteps: 8,
            selfPID: 100
        )

        let didFirstPause = await controller.pauseIfPlaying(waitForSilence: true)
        XCTAssertTrue(didFirstPause)
        try await Task.sleep(for: .milliseconds(40))

        // Start resume with 160ms fade-in in background, then interrupt halfway through.
        await controller.resumeIfPaused(afterDelayMilliseconds: 10)
        try await Task.sleep(for: .milliseconds(70))

        let interruptedVolume = volumeMock.currentVolume ?? 0
        XCTAssertGreaterThan(interruptedVolume, 0.0)
        XCTAssertLessThan(interruptedVolume, 0.75)

        let secondPause = await controller.pauseIfPlaying(waitForSilence: true)
        XCTAssertTrue(secondPause)

        try await Task.sleep(for: .milliseconds(40))
        await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play, .pause, .play])
        XCTAssertEqual(
            volumeMock.currentVolume ?? -1,
            0.8,
            accuracy: 0.001,
            "Interrupting mid-fade-in must preserve the original 0.8 target volume"
        )
    }

    func testManualUserVolumeChangeAbortsFadeAndPreservesUserVolume() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 505, bundleID: "com.spotify.client")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.7)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
            },
            volumeController: volumeMock,
            fadeOutDurationMilliseconds: 160,
            fadeOutSteps: 8,
            postPauseDrainMilliseconds: 20,
            postPlayWarmupMilliseconds: 10,
            fadeInDurationMilliseconds: 80,
            fadeInSteps: 4,
            manualVolumeTolerance: 0.03,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: false)
        XCTAssertTrue(didPause)
        try await Task.sleep(for: .milliseconds(45))

        // Simulate user turning volume up manually mid-fade.
        volumeMock.simulateExternalVolumeChange(0.88)
        let writeCountAtOverride = volumeMock.writtenVolumes.count

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(commands.withLock { $0 }, [.pause])
        XCTAssertEqual(volumeMock.writtenVolumes.count, writeCountAtOverride, "Controller must stop writing volume after user override")
        XCTAssertEqual(volumeMock.currentVolume ?? -1, 0.88, accuracy: 0.001)

        await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
        XCTAssertEqual(volumeMock.currentVolume ?? -1, 0.88, accuracy: 0.001)
    }

    func testShutdownSynchronouslyRestoresAttenuatedVolume() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 506, bundleID: "com.spotify.client")
        ])
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.65)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { _ in },
            volumeController: volumeMock,
            fadeOutDurationMilliseconds: 200,
            fadeOutSteps: 10,
            postPauseDrainMilliseconds: 100,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: false)
        XCTAssertTrue(didPause)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThan(volumeMock.currentVolume ?? 1.0, 0.65)

        controller.shutdownSynchronously()
        XCTAssertEqual(volumeMock.currentVolume ?? -1, 0.65, accuracy: 0.001)
        await controller.cancelPendingResume()
    }

    func testBluetoothQuantizedAndLaggedReadbackCompletesFadeOutAndFadeIn() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 507, bundleID: "com.spotify.client")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let volumeMock = MockSystemOutputVolumeController(
            initialVolume: 0.5,
            quantizationStep: 1.0 / 16.0,
            readbackLagWrites: 2
        )

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    activeState.withLock { $0 = [] }
                } else {
                    activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 507, bundleID: "com.spotify.client")] }
                }
            },
            volumeController: volumeMock,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 60,
            fadeOutSteps: 6,
            postPauseDrainMilliseconds: 20,
            postPlayWarmupMilliseconds: 15,
            fadeInDurationMilliseconds: 100,
            fadeInSteps: 8,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: false)
        XCTAssertTrue(didPause)

        // Wait for background fade-out + pause + drain restore.
        try await Task.sleep(for: .milliseconds(130))
        XCTAssertEqual(commands.withLock { $0 }, [.pause])
        XCTAssertEqual(volumeMock.latestWrittenVolume ?? -1, 0.5, accuracy: 0.0625)

        // Resume with lagged readback (fade-in step 2 initially sees pre-drop stale 0.5).
        await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
        XCTAssertEqual(
            volumeMock.latestWrittenVolume ?? -1,
            0.5,
            accuracy: 0.0625,
            "Quantized & lagged Bluetooth readbacks must not abort fade-in recovery"
        )
    }

    func testResumeFallsBackToSavedVolumeWhenLiveReadbackIsStaleNearZero() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 508, bundleID: "com.spotify.client")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.65)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    activeState.withLock { $0 = [] }
                } else {
                    activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 508, bundleID: "com.spotify.client")] }
                }
            },
            volumeController: volumeMock,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 40,
            fadeOutSteps: 4,
            postPauseDrainMilliseconds: 15,
            postPlayWarmupMilliseconds: 10,
            fadeInDurationMilliseconds: 40,
            fadeInSteps: 4,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: true)
        XCTAssertTrue(didPause)
        try await Task.sleep(for: .milliseconds(50))

        // Simulate bluetoothd transiently reporting 0.0 right before resume.
        volumeMock.simulateExternalVolumeChange(0.0)

        await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
        XCTAssertEqual(
            volumeMock.currentVolume ?? -1,
            0.65,
            accuracy: 0.001,
            "Resume must fall back to savedRestoreVolume if live readback is transiently near zero"
        )
    }
}

private final class MockSystemOutputVolumeController: SystemOutputVolumeControlling, @unchecked Sendable {
    private struct State: Sendable {
        var deviceID: AudioDeviceID = 77
        var currentVolume: Float?
        var readHistory: [Float] = []
        var writtenVolumes: [Float] = []
        var quantizationStep: Float?
        var readbackLagWrites: Int = 0
        var onSetVolume: (@Sendable (Float) -> Void)?
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(
        initialVolume: Float?,
        quantizationStep: Float? = nil,
        readbackLagWrites: Int = 0
    ) {
        var initial = State(
            currentVolume: initialVolume,
            quantizationStep: quantizationStep,
            readbackLagWrites: readbackLagWrites
        )
        if let initialVolume {
            initial.readHistory = [initialVolume]
        }
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    var currentVolume: Float? {
        lock.withLock { $0.currentVolume }
    }

    var latestWrittenVolume: Float? {
        lock.withLock { $0.writtenVolumes.last }
    }

    var writtenVolumes: [Float] {
        lock.withLock { $0.writtenVolumes }
    }

    var onSetVolume: (@Sendable (Float) -> Void)? {
        get { lock.withLock { $0.onSetVolume } }
        set { lock.withLock { $0.onSetVolume = newValue } }
    }

    func defaultOutputDeviceID() -> AudioDeviceID {
        lock.withLock { $0.deviceID }
    }

    func currentOutputVolume(deviceID _: AudioDeviceID) -> Float? {
        lock.withLock { state in
            guard let live = state.currentVolume else { return nil }
            guard state.readbackLagWrites > 0, !state.readHistory.isEmpty else {
                return live
            }
            let idx = max(0, state.readHistory.count - 1 - state.readbackLagWrites)
            return state.readHistory[idx]
        }
    }

    @discardableResult
    func setOutputVolume(deviceID _: AudioDeviceID, volume: Float) -> Bool {
        let callback = lock.withLock { state -> (@Sendable (Float) -> Void)? in
            guard state.currentVolume != nil else { return nil }
            var clamped = min(max(volume, 0.0), 1.0)
            if let step = state.quantizationStep, step > 0 {
                clamped = min(max((clamped / step).rounded() * step, 0.0), 1.0)
            }
            state.currentVolume = clamped
            state.readHistory.append(clamped)
            state.writtenVolumes.append(clamped)
            return state.onSetVolume
        }
        callback?(lock.withLock { $0.currentVolume ?? 0 })
        return true
    }

    func simulateExternalVolumeChange(_ volume: Float) {
        lock.withLock { state in
            state.currentVolume = volume
            state.readHistory.append(volume)
        }
    }
}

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

    func testBluetoothA2DPToHFPSwitchDuringPauseWaitsForA2DPReturnAndRestoresOriginalVolume() async throws {
        let hw = DualProfileBluetoothHardwareMock(
            deviceID: 100,
            a2dpVolume: 0.60,
            hfpVolume: 0.25
        )
        let arbiter = OutputVolumeArbiter(hardware: hw)
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let logs = OSAllocatedUnfairLock(initialState: [String]())

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: {
                [ActiveAudioOutputProcess(pid: 601, bundleID: "com.spotify.client")]
            },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    // Simulate dictation capture switching AirPods from A2DP ('tacl') to HFP ('tsco').
                    hw.switchProfile(deviceID: 100, to: BluetoothAudioProfile.sco.rawValue)
                }
            },
            volumeController: arbiter,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 40,
            fadeOutSteps: 4,
            postPauseDrainMilliseconds: 25,
            postPlayWarmupMilliseconds: 10,
            fadeInDurationMilliseconds: 40,
            fadeInSteps: 4,
            profileRestoreTimeoutMilliseconds: 800,
            profileSettleDelayMilliseconds: 15,
            reconcileCheckDelaysMilliseconds: [15, 25],
            diagnosticLogger: { msg in logs.withLock { $0.append(msg) } },
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: true)
        XCTAssertTrue(didPause)

        // Allow postPauseRestoreTask to run while still in HFP ('tsco').
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(
            hw.volume(deviceID: 100, profile: BluetoothAudioProfile.sco.rawValue) ?? -1,
            0.25,
            accuracy: 0.001,
            "Quiet restore during HFP must never overwrite HFP volume with A2DP baseVolume"
        )
        XCTAssertEqual(
            hw.volume(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue) ?? -1,
            0.0,
            accuracy: 0.001,
            "A2DP volume remains at 0 until Bluetooth switches back to A2DP"
        )
        XCTAssertTrue(logs.withLock { $0.contains { $0.contains("媒体静默恢复已延后") } })

        // Flip back to A2DP (still carrying stale 0.0) asynchronously 60ms after resume begins.
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            hw.switchProfile(deviceID: 100, to: BluetoothAudioProfile.a2dp.rawValue)
        }

        await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
        XCTAssertEqual(
            hw.volume(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue) ?? -1,
            0.60,
            accuracy: 0.001,
            "A2DP volume must return to original 0.60 once Bluetooth switches back to 'tacl'"
        )
        XCTAssertEqual(
            hw.volume(deviceID: 100, profile: BluetoothAudioProfile.sco.rawValue) ?? -1,
            0.25,
            accuracy: 0.001
        )
    }

    func testResumeRestoresOriginalBaseVolumeWhenQuietRestoreFailedAndLiveIsLow() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 602, bundleID: "com.spotify.client")
        ])
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.60)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    activeState.withLock { $0 = [] }
                    volumeMock.setFailWrites(true)
                } else {
                    activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 602, bundleID: "com.spotify.client")] }
                }
            },
            volumeController: volumeMock,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 30,
            fadeOutSteps: 3,
            postPauseDrainMilliseconds: 20,
            postPlayWarmupMilliseconds: 10,
            fadeInDurationMilliseconds: 30,
            fadeInSteps: 3,
            reconcileCheckDelaysMilliseconds: [15],
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: true)
        XCTAssertTrue(didPause)
        try await Task.sleep(for: .milliseconds(50))

        // Quiet restore failed while writes failed; hardware reports lowered 0.15 (>= old 0.08 cutoff).
        volumeMock.setFailWrites(false)
        volumeMock.simulateExternalVolumeChange(0.15)

        await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
        XCTAssertEqual(
            volumeMock.currentVolume ?? -1,
            0.60,
            accuracy: 0.001,
            "Resume must restore original 0.60 baseVolume instead of downgrading to lowered 0.15"
        )
    }

    func testMidFadeInSingleBluetoothdZeroDipDoesNotAbortRecovery() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 603, bundleID: "com.apple.Music")
        ])
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.60)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendMediaCommand: { command in
                if command == .pause {
                    activeState.withLock { $0 = [] }
                } else {
                    activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 603, bundleID: "com.apple.Music")] }
                }
            },
            volumeController: volumeMock,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 30,
            fadeOutSteps: 3,
            postPauseDrainMilliseconds: 15,
            postPlayWarmupMilliseconds: 5,
            fadeInDurationMilliseconds: 60,
            fadeInSteps: 6,
            reconcileCheckDelaysMilliseconds: [15],
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying(waitForSilence: true)
        XCTAssertTrue(didPause)
        try await Task.sleep(for: .milliseconds(45))

        // Inject a single transient 0.0 readback dip on step 4 during fade-in.
        volumeMock.injectSingleZeroDipOnNextReads(triggerAfterReads: 3)

        await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(
            volumeMock.currentVolume ?? -1,
            0.60,
            accuracy: 0.001,
            "A single transient bluetoothd 0.0 dip mid-fade-in must not abort recovery"
        )
    }

    func testPostFadeReconciliationLoopReassertsTargetAfterLateDropOrWriteFailure() async throws {
        // Part A: final ramp step fails, reconciliation loop catches and re-writes targetVolume.
        let volumeMock = MockSystemOutputVolumeController(initialVolume: 0.60)
        let activeA = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 604, bundleID: "com.spotify.client")
        ])
        let controllerA = MediaPlaybackController(
            activeOutputProcessesProvider: { activeA.withLock { $0 } },
            sendMediaCommand: { command in
                if command == .pause { activeA.withLock { $0 = [] } }
            },
            volumeController: volumeMock,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 25,
            fadeOutSteps: 3,
            postPauseDrainMilliseconds: 10,
            postPlayWarmupMilliseconds: 5,
            fadeInDurationMilliseconds: 30,
            fadeInSteps: 3,
            reconcileCheckDelaysMilliseconds: [15, 25, 35],
            selfPID: 100
        )

        _ = await controllerA.pauseIfPlaying(waitForSilence: true)
        try await Task.sleep(for: .milliseconds(35))
        // Fail only the 4th write after .play (0.0, step1, step2 succeeded; step3 fails; reconcile retries).
        volumeMock.failNthUpcomingWrite(4)
        await controllerA.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(volumeMock.currentVolume ?? -1, 0.60, accuracy: 0.001)

        // Part B: Bluetooth late drop after ramp finishes is corrected by the reconciliation loop.
        let hw = DualProfileBluetoothHardwareMock(deviceID: 100, a2dpVolume: 0.60, hfpVolume: 0.25)
        let arbiter = OutputVolumeArbiter(hardware: hw)
        let activeB = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 605, bundleID: "com.spotify.client")
        ])
        let controllerB = MediaPlaybackController(
            activeOutputProcessesProvider: { activeB.withLock { $0 } },
            sendMediaCommand: { command in
                if command == .pause {
                    activeB.withLock { $0 = [] }
                } else {
                    activeB.withLock { $0 = [ActiveAudioOutputProcess(pid: 605, bundleID: "com.spotify.client")] }
                    // Simulate bluetoothd dropping A2DP volume to 0.0 ~25ms after .play once ramp completes.
                    Task {
                        try? await Task.sleep(for: .milliseconds(25))
                        hw.setVolumeDirectly(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue, volume: 0.0)
                    }
                }
            },
            volumeController: arbiter,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 20,
            fadeOutSteps: 2,
            postPauseDrainMilliseconds: 10,
            postPlayWarmupMilliseconds: 5,
            fadeInDurationMilliseconds: 10,
            fadeInSteps: 2,
            reconcileCheckDelaysMilliseconds: [40, 40],
            selfPID: 100
        )

        _ = await controllerB.pauseIfPlaying(waitForSilence: true)
        try await Task.sleep(for: .milliseconds(30))
        await controllerB.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(
            hw.volume(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue) ?? -1,
            0.60,
            accuracy: 0.001,
            "Reconciliation loop must restore target volume after late Bluetooth drop"
        )
    }

    func testDefaultOutputDeviceSwitchDuringRecordingDoesNotMutateNewDeviceVolume() async throws {
        // Subcase A: switch to another default device while original device remains alive.
        let hw = DualProfileBluetoothHardwareMock(deviceID: 100, a2dpVolume: 0.60, hfpVolume: 0.25)
        hw.addDevice(deviceID: 200, profile: nil, volume: 0.40)
        let arbiter = OutputVolumeArbiter(hardware: hw)
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let activeA = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 606, bundleID: "com.spotify.client")
        ])

        let controllerA = MediaPlaybackController(
            activeOutputProcessesProvider: { activeA.withLock { $0 } },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    activeA.withLock { $0 = [] }
                    hw.switchProfile(deviceID: 100, to: BluetoothAudioProfile.sco.rawValue)
                }
            },
            volumeController: arbiter,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 20,
            fadeOutSteps: 2,
            postPauseDrainMilliseconds: 10,
            postPlayWarmupMilliseconds: 5,
            fadeInDurationMilliseconds: 20,
            fadeInSteps: 2,
            reconcileCheckDelaysMilliseconds: [15],
            selfPID: 100
        )

        _ = await controllerA.pauseIfPlaying(waitForSilence: true)
        try await Task.sleep(for: .milliseconds(30))
        hw.switchProfile(deviceID: 100, to: BluetoothAudioProfile.a2dp.rawValue)
        hw.setDefaultOutputDeviceID(200)

        await controllerA.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
        XCTAssertEqual(hw.volume(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue) ?? -1, 0.60, accuracy: 0.001)
        XCTAssertEqual(hw.volume(deviceID: 200, profile: nil) ?? -1, 0.40, accuracy: 0.001)
        XCTAssertEqual(hw.writeCount(for: 200), 0, "Unrelated new output device must never be written")

        // Subcase B: original device disconnects mid-recording.
        hw.setDefaultOutputDeviceID(100)
        hw.setVolumeDirectly(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue, volume: 0.60)
        let commandsB = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())
        let activeB = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 607, bundleID: "com.spotify.client")
        ])
        let controllerB = MediaPlaybackController(
            activeOutputProcessesProvider: { activeB.withLock { $0 } },
            sendMediaCommand: { command in
                commandsB.withLock { $0.append(command) }
                if command == .pause { activeB.withLock { $0 = [] } }
            },
            volumeController: arbiter,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 20,
            fadeOutSteps: 2,
            postPauseDrainMilliseconds: 10,
            postPlayWarmupMilliseconds: 5,
            fadeInDurationMilliseconds: 20,
            fadeInSteps: 2,
            reconcileCheckDelaysMilliseconds: [15],
            selfPID: 100
        )

        _ = await controllerB.pauseIfPlaying(waitForSilence: true)
        try await Task.sleep(for: .milliseconds(30))
        let writesOn100BeforeDisconnect = hw.writeCount(for: 100)
        hw.setAlive(deviceID: 100, isAlive: false)
        hw.setDefaultOutputDeviceID(200)

        await controllerB.resumeIfPaused(afterDelayMilliseconds: 0)
        XCTAssertEqual(commandsB.withLock { $0 }, [.pause, .play])
        XCTAssertEqual(hw.writeCount(for: 100), writesOn100BeforeDisconnect)
        XCTAssertEqual(hw.writeCount(for: 200), 0)
    }

    func testRapidRerecordWhileWaitingForBluetoothA2DPPreservesOriginalVolumeWithoutSendingPlay() async throws {
        let hw = DualProfileBluetoothHardwareMock(deviceID: 100, a2dpVolume: 0.60, hfpVolume: 0.25)
        let arbiter = OutputVolumeArbiter(hardware: hw)
        let commands = OSAllocatedUnfairLock(initialState: [MediaPlaybackCommand]())

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: {
                [ActiveAudioOutputProcess(pid: 608, bundleID: "com.spotify.client")]
            },
            sendMediaCommand: { command in
                commands.withLock { $0.append(command) }
                if command == .pause {
                    hw.switchProfile(deviceID: 100, to: BluetoothAudioProfile.sco.rawValue)
                }
            },
            volumeController: arbiter,
            pausePollIntervalMilliseconds: 5,
            pauseSettleDelayMilliseconds: 5,
            fadeOutDurationMilliseconds: 30,
            fadeOutSteps: 3,
            postPauseDrainMilliseconds: 20,
            postPlayWarmupMilliseconds: 5,
            fadeInDurationMilliseconds: 30,
            fadeInSteps: 3,
            profileRestoreTimeoutMilliseconds: 600,
            profileSettleDelayMilliseconds: 10,
            reconcileCheckDelaysMilliseconds: [15],
            selfPID: 100
        )

        let firstPause = await controller.pauseIfPlaying(waitForSilence: true)
        XCTAssertTrue(firstPause)
        try await Task.sleep(for: .milliseconds(45))

        // Start resume while still in HFP ('tsco'), then interrupt with a new dictation before 'tacl' returns.
        let pendingResume = Task {
            await controller.resumeIfPaused(afterDelayMilliseconds: 0)
        }
        try await Task.sleep(for: .milliseconds(30))

        let secondPause = await controller.pauseIfPlaying(waitForSilence: false)
        XCTAssertFalse(secondPause)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(commands.withLock { $0 }, [.pause], "Interrupted profile-wait resume must not send .play")

        // Finish second recording, switch back to A2DP, and resume once cleanly.
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            hw.switchProfile(deviceID: 100, to: BluetoothAudioProfile.a2dp.rawValue)
        }
        await pendingResume.value
        await controller.resumeIfPaused(afterDelayMilliseconds: 0)

        XCTAssertEqual(commands.withLock { $0 }, [.pause, .play])
        XCTAssertEqual(
            hw.volume(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue) ?? -1,
            0.60,
            accuracy: 0.001
        )
    }

    func testOutputVolumeArbiterFencingTokenRejectsStaleWrites() {
        let hw = DualProfileBluetoothHardwareMock(deviceID: 100, a2dpVolume: 0.60, hfpVolume: 0.25)
        let arbiter = OutputVolumeArbiter(hardware: hw)
        let domain = OutputVolumeDomain(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue)

        let lease1 = arbiter.beginMediaAttenuation(domain: domain, baseVolume: 0.60)
        let lease2 = arbiter.beginMediaAttenuation(domain: domain, baseVolume: 0.80)

        XCTAssertLessThan(lease1.token, lease2.token)
        XCTAssertFalse(arbiter.writeMediaVolume(token: lease1.token, domain: domain, volume: 0.10))
        XCTAssertEqual(hw.volume(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue) ?? -1, 0.60, accuracy: 0.001)

        XCTAssertTrue(arbiter.writeMediaVolume(token: lease2.token, domain: domain, volume: 0.20))
        XCTAssertEqual(hw.volume(deviceID: 100, profile: BluetoothAudioProfile.a2dp.rawValue) ?? -1, 0.20, accuracy: 0.001)

        let hfp1 = arbiter.issueStereoHFPToken()
        let hfp2 = arbiter.issueStereoHFPToken()
        XCTAssertLessThan(hfp1, hfp2)
        hw.switchProfile(deviceID: 100, to: BluetoothAudioProfile.sco.rawValue)
        XCTAssertFalse(arbiter.writeStereoHFPVolume(token: hfp1, deviceID: 100, volume: 0.10, expectedProfile: BluetoothAudioProfile.sco.rawValue))
        XCTAssertTrue(arbiter.writeStereoHFPVolume(token: hfp2, deviceID: 100, volume: 0.50, expectedProfile: BluetoothAudioProfile.sco.rawValue))
        XCTAssertEqual(hw.volume(deviceID: 100, profile: BluetoothAudioProfile.sco.rawValue) ?? -1, 0.50, accuracy: 0.001)
    }
}

private final class DualProfileBluetoothHardwareMock: BluetoothAudioHardwareProviding, @unchecked Sendable {
    private struct DeviceState: Sendable {
        var alive: Bool = true
        var currentProfile: UInt32?
        var profileVolumes: [UInt32: Float] = [:]
        var plainVolume: Float = 0.5
        var writeCount: Int = 0
    }

    private struct State: Sendable {
        var defaultOutputID: AudioDeviceID
        var devices: [AudioDeviceID: DeviceState]
        var listeners: [(AudioDeviceID, @Sendable () -> Void)] = []
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(deviceID: AudioDeviceID, a2dpVolume: Float, hfpVolume: Float) {
        let initialDevice = DeviceState(
            alive: true,
            currentProfile: BluetoothAudioProfile.a2dp.rawValue,
            profileVolumes: [
                BluetoothAudioProfile.a2dp.rawValue: a2dpVolume,
                BluetoothAudioProfile.sco.rawValue: hfpVolume
            ]
        )
        self.lock = OSAllocatedUnfairLock(
            initialState: State(defaultOutputID: deviceID, devices: [deviceID: initialDevice])
        )
    }

    func addDevice(deviceID: AudioDeviceID, profile: UInt32?, volume: Float) {
        lock.withLock { state in
            state.devices[deviceID] = DeviceState(
                alive: true,
                currentProfile: profile,
                profileVolumes: profile.map { [$0: volume] } ?? [:],
                plainVolume: volume
            )
        }
    }

    func setDefaultOutputDeviceID(_ deviceID: AudioDeviceID) {
        lock.withLock { $0.defaultOutputID = deviceID }
    }

    func setAlive(deviceID: AudioDeviceID, isAlive: Bool) {
        lock.withLock { $0.devices[deviceID]?.alive = isAlive }
    }

    func switchProfile(deviceID: AudioDeviceID, to profile: UInt32) {
        let callbacks = lock.withLock { state -> [@Sendable () -> Void] in
            state.devices[deviceID]?.currentProfile = profile
            return state.listeners.filter { $0.0 == deviceID }.map(\.1)
        }
        for cb in callbacks {
            cb()
        }
    }

    func setVolumeDirectly(deviceID: AudioDeviceID, profile: UInt32?, volume: Float) {
        lock.withLock { state in
            if let profile {
                state.devices[deviceID]?.profileVolumes[profile] = volume
            } else {
                state.devices[deviceID]?.plainVolume = volume
            }
        }
    }

    func volume(deviceID: AudioDeviceID, profile: UInt32?) -> Float? {
        lock.withLock { state in
            guard let device = state.devices[deviceID] else { return nil }
            if let profile {
                return device.profileVolumes[profile]
            }
            return device.plainVolume
        }
    }

    func writeCount(for deviceID: AudioDeviceID) -> Int {
        lock.withLock { $0.devices[deviceID]?.writeCount ?? 0 }
    }

    func allDevices() -> [AudioDeviceID] { lock.withLock { Array($0.devices.keys) } }
    func defaultOutputDeviceID() -> AudioDeviceID { lock.withLock { $0.defaultOutputID } }
    func defaultInputDeviceID() -> AudioDeviceID { 0 }
    func isAlive(_ deviceID: AudioDeviceID) -> Bool { lock.withLock { $0.devices[deviceID]?.alive ?? false } }
    func isRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool { false }
    func transportType(_ deviceID: AudioDeviceID) -> UInt32? { kAudioDeviceTransportTypeBluetooth }
    func deviceName(_ deviceID: AudioDeviceID) -> String? { "DualProfileMock" }
    func deviceUID(_ deviceID: AudioDeviceID) -> String? { "MOCK:\(deviceID)" }
    func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double { 48_000 }
    func streamCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int { 1 }
    func relatedDevices(_ deviceID: AudioDeviceID) -> [AudioDeviceID] { [] }
    func stereoHFPSupported(_ deviceID: AudioDeviceID) -> Bool { true }
    func stereoHFPAllowed(_ deviceID: AudioDeviceID) -> Bool? { true }
    func stereoHFPEnabled(_ deviceID: AudioDeviceID) -> Bool { true }
    func isFormatSettable(_ deviceID: AudioDeviceID) -> Bool { true }
    func currentAudioProfile(_ deviceID: AudioDeviceID) -> UInt32? {
        lock.withLock { $0.devices[deviceID]?.currentProfile }
    }
    func setBluetoothFormat(_ deviceID: AudioDeviceID, format: UInt32) -> OSStatus { noErr }

    func getVirtualMainVolume(_ deviceID: AudioDeviceID) -> Float? {
        lock.withLock { state in
            guard let device = state.devices[deviceID] else { return nil }
            if let profile = device.currentProfile {
                return device.profileVolumes[profile]
            }
            return device.plainVolume
        }
    }

    func hasSettableVirtualMainVolume(_ deviceID: AudioDeviceID) -> Bool { true }
    func hasSettableVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool { false }
    func getChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float? { nil }
    func setChannelVolume(_ deviceID: AudioDeviceID, element: AudioObjectPropertyElement, volume: Float) -> OSStatus {
        kAudioHardwareUnsupportedOperationError
    }

    func setVirtualMainVolume(_ deviceID: AudioDeviceID, volume: Float) -> OSStatus {
        lock.withLock { state in
            guard var device = state.devices[deviceID], device.alive else { return kAudioHardwareBadDeviceError }
            if let profile = device.currentProfile {
                device.profileVolumes[profile] = volume
            } else {
                device.plainVolume = volume
            }
            device.writeCount += 1
            state.devices[deviceID] = device
            return noErr
        }
    }

    func addPropertyListener(
        objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        queue: DispatchQueue,
        block: @escaping @Sendable () -> Void
    ) -> CoreAudioListenerToken? {
        lock.withLock { state in
            state.listeners.append((objectID, block))
        }
        return nil
    }

    func discoverBluetoothHeadsets() -> [BluetoothHeadsetDevice] { [] }
}

private final class MockSystemOutputVolumeController: SystemOutputVolumeControlling, @unchecked Sendable {
    private struct State: Sendable {
        var deviceID: AudioDeviceID = 77
        var currentVolume: Float?
        var readHistory: [Float] = []
        var writtenVolumes: [Float] = []
        var quantizationStep: Float?
        var readbackLagWrites: Int = 0
        var failWrites = false
        var failNthUpcomingWrite: Int?
        var upcomingWriteIndex = 0
        var zeroDipTriggerAfterReads: Int?
        var upcomingReadCount = 0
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

    func setFailWrites(_ fail: Bool) {
        lock.withLock { $0.failWrites = fail }
    }

    func failNthUpcomingWrite(_ n: Int) {
        lock.withLock {
            $0.failNthUpcomingWrite = n
            $0.upcomingWriteIndex = 0
        }
    }

    func injectSingleZeroDipOnNextReads(triggerAfterReads: Int) {
        lock.withLock {
            $0.zeroDipTriggerAfterReads = triggerAfterReads
            $0.upcomingReadCount = 0
        }
    }

    func defaultOutputDeviceID() -> AudioDeviceID {
        lock.withLock { $0.deviceID }
    }

    func currentOutputVolume(deviceID _: AudioDeviceID) -> Float? {
        lock.withLock { state in
            if let trigger = state.zeroDipTriggerAfterReads {
                state.upcomingReadCount += 1
                if state.upcomingReadCount == trigger {
                    state.zeroDipTriggerAfterReads = nil
                    return 0.0
                }
            }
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
        let result = lock.withLock { state -> (Bool, (@Sendable (Float) -> Void)?, Float) in
            if state.failWrites {
                return (false, nil, 0)
            }
            if let targetFailNth = state.failNthUpcomingWrite {
                state.upcomingWriteIndex += 1
                if state.upcomingWriteIndex == targetFailNth {
                    state.failNthUpcomingWrite = nil
                    return (false, nil, 0)
                }
            }
            guard state.currentVolume != nil else { return (true, nil, 0) }
            var clamped = min(max(volume, 0.0), 1.0)
            if let step = state.quantizationStep, step > 0 {
                clamped = min(max((clamped / step).rounded() * step, 0.0), 1.0)
            }
            state.currentVolume = clamped
            state.readHistory.append(clamped)
            state.writtenVolumes.append(clamped)
            return (true, state.onSetVolume, clamped)
        }
        if result.0 {
            result.1?(result.2)
        }
        return result.0
    }

    func simulateExternalVolumeChange(_ volume: Float) {
        lock.withLock { state in
            state.currentVolume = volume
            state.readHistory.append(volume)
        }
    }
}

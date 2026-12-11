import Foundation
import os
import XCTest
@testable import VoiceInput

final class MediaPlaybackControllerTests: XCTestCase {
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
}

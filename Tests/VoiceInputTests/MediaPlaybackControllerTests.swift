import Foundation
import os
import XCTest
@testable import VoiceInput

final class MediaPlaybackControllerTests: XCTestCase {
    func testPausesPlayingMediaAndResumesAfterDelayWhenStillPaused() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 501, bundleID: "com.apple.podcasts")
        ])
        let commandCount = OSAllocatedUnfairLock(initialState: 0)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendPlayPauseCommand: {
                let count = commandCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if count == 1 {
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
        XCTAssertEqual(commandCount.withLock { $0 }, 1)

        await controller.resumeIfPaused(afterDelayMilliseconds: 25)
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(commandCount.withLock { $0 }, 2)
    }

    func testDoesNothingWhenNoMediaIsPlaying() async throws {
        let commandCount = OSAllocatedUnfairLock(initialState: 0)
        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { [] },
            sendPlayPauseCommand: { commandCount.withLock { $0 += 1 } },
            pauseConfirmationTimeoutMilliseconds: 50,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertFalse(didPause)
        await controller.resumeIfPaused(afterDelayMilliseconds: 10)
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(commandCount.withLock { $0 }, 0)
    }

    func testExcludesSelfSystemSoundsAndVoiceCallApps() async throws {
        let activeProcesses = [
            ActiveAudioOutputProcess(pid: 100, bundleID: "com.shawn.voiceinput"),
            ActiveAudioOutputProcess(pid: 101, bundleID: "systemsoundserverd"),
            ActiveAudioOutputProcess(pid: 102, bundleID: "us.zoom.xos"),
            ActiveAudioOutputProcess(pid: 103, bundleID: "com.apple.FaceTime"),
            ActiveAudioOutputProcess(pid: 104, bundleID: "com.tencent.meeting"),
            ActiveAudioOutputProcess(pid: 105, bundleID: "com.tencent.xinWeChat"),
            ActiveAudioOutputProcess(pid: 106, bundleID: "com.apple.avconferenced")
        ]
        XCTAssertTrue(
            MediaPlaybackController.filterPausableMediaProcesses(activeProcesses, selfPID: 100).isEmpty
        )

        let commandCount = OSAllocatedUnfairLock(initialState: 0)
        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeProcesses },
            sendPlayPauseCommand: { commandCount.withLock { $0 += 1 } },
            pauseConfirmationTimeoutMilliseconds: 50,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertFalse(didPause)
        XCTAssertEqual(commandCount.withLock { $0 }, 0)
    }

    func testClearsPauseOwnershipWhenTargetAppIgnoresPlayPause() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 601, bundleID: "com.google.Chrome.helper")
        ])
        let commandCount = OSAllocatedUnfairLock(initialState: 0)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendPlayPauseCommand: {
                // Intentionally leave target running to simulate an unresponsive web player
                commandCount.withLock { $0 += 1 }
            },
            pauseConfirmationTimeoutMilliseconds: 40,
            pausePollIntervalMilliseconds: 10,
            pauseSettleDelayMilliseconds: 10,
            selfPID: 100
        )

        let didPause = await controller.pauseIfPlaying()
        XCTAssertFalse(didPause, "pauseIfPlaying must report false when every target ignores Play/Pause")
        XCTAssertEqual(commandCount.withLock { $0 }, 1)

        activeState.withLock { $0 = [] }

        await controller.resumeIfPaused(afterDelayMilliseconds: 10)
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(commandCount.withLock { $0 }, 1, "Must not send a second Play/Pause after pause had no effect")
    }

    func testDoesNotToggleIfUserManuallyResumedBeforeDictationEnded() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 701, bundleID: "com.spotify.client")
        ])
        let commandCount = OSAllocatedUnfairLock(initialState: 0)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendPlayPauseCommand: {
                let count = commandCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if count == 1 {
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

        // User manually presses play on Spotify during dictation
        activeState.withLock { $0 = [ActiveAudioOutputProcess(pid: 701, bundleID: "com.spotify.client")] }

        await controller.resumeIfPaused(afterDelayMilliseconds: 10)
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(commandCount.withLock { $0 }, 1, "Must not send Play/Pause when playback is already active")
    }

    func testRapidBackToBackRecordingsCancelPendingResumeWithoutDoubleToggling() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 801, bundleID: "com.apple.Music")
        ])
        let commandCount = OSAllocatedUnfairLock(initialState: 0)

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendPlayPauseCommand: {
                let count = commandCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if count == 1 {
                    activeState.withLock { $0 = [] }
                } else if count == 2 {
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
        XCTAssertEqual(commandCount.withLock { $0 }, 1, "Pending resume from recording 1 must stay cancelled")

        // Recording 2 finishes and resumes once cleanly
        await controller.resumeIfPaused(afterDelayMilliseconds: 15)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(commandCount.withLock { $0 }, 2)
    }

    func testPauseIfPlayingWaitsUntilAudioOutputStopsAndSettlesBeforeReturning() async throws {
        let activeState = OSAllocatedUnfairLock(initialState: [
            ActiveAudioOutputProcess(pid: 901, bundleID: "com.apple.podcasts")
        ])

        let controller = MediaPlaybackController(
            activeOutputProcessesProvider: { activeState.withLock { $0 } },
            sendPlayPauseCommand: {
                Task {
                    try? await Task.sleep(for: .milliseconds(50))
                    activeState.withLock { $0 = [] }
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
        XCTAssertTrue(activeState.withLock { $0 }.isEmpty)
        XCTAssertGreaterThanOrEqual(elapsed, 0.065)
        XCTAssertLessThan(elapsed, 0.25)
    }
}

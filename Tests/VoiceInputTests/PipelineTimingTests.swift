import Foundation
import os
import XCTest
@testable import VoiceInput

/// `PipelineTiming` encoding and the `PipelineTimingRecording` marks behind it.
final class PipelineTimingTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() async throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vi-timing-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
    }

    // MARK: - Data shape

    func testPipelineTimingRoundTripsThroughJSONLine() throws {
        let record = PipelineTiming(
            appVersion: "0.1.24",
            startedAt: "2026-12-19T10:00:00Z",
            mode: PipelineTiming.modeRealtime,
            httpFallback: nil,
            sttModel: "gpt-4o-transcribe",
            polish: true,
            polishModel: "gpt-4o-mini",
            stopTrigger: "hold",
            startMs: 12,
            audioMs: 3400,
            audioBytes: 108_844,
            tailMs: 181,
            handshakeWaitMs: nil,
            committed: true,
            commitWaitMs: 640,
            completedBeforeStop: false,
            lastCompletedLeadMs: nil,
            uncommittedBytesAtStop: 9_600,
            currentSegmentCharsAtStop: 0,
            httpMs: nil,
            llmMs: 900,
            pasteMs: 45,
            holdToInsertMs: 1_766,
            outcome: PipelineTiming.outcomePasted,
            failReason: nil,
            events: PipelineTiming.EventCounts(speechStarted: 2, speechStopped: 1, delta: 14, completed: 1, failed: 0)
        )

        let line = try JSONLineSink.encode(record)
        XCTAssertTrue(line.hasSuffix("\n"))
        XCTAssertEqual(line.filter(\.isNewline).count, 1, "one record must be exactly one line")

        let decoded = try JSONDecoder().decode(PipelineTiming.self, from: Data(line.utf8))
        XCTAssertEqual(decoded, record)
        XCTAssertEqual(decoded.schema, 1)
    }

    func testOldSettingsJSONWithoutSwitchesDecodesToOff() throws {
        let json = Data(#"{"gatewayBaseURL":"http://127.0.0.1:8091","sttModel":"whisper-1"}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: json)
        XCTAssertFalse(settings.pipelineTimingExport)
        XCTAssertFalse(settings.realtimeFrameDump)
        XCTAssertEqual(AppSettings.default.pipelineTimingExport, false)
        XCTAssertEqual(AppSettings.default.realtimeFrameDump, false)
    }

    // MARK: - Recorder

    func testRecordDurationsComeOnlyFromTheInjectedClock() throws {
        let clock = ManualPipelineClock()
        var timing = PipelineTimingRecording(clock: clock)
        XCTAssertFalse(timing.hasStop)

        timing.begin(stopTrigger: "hold", wallClock: Date(timeIntervalSince1970: 1_700_000_000))
        clock.advance(ms: 12)
        timing.markRecordingStarted()
        XCTAssertEqual(timing.startMs, 12)

        clock.advance(ms: 3_400)
        timing.markStopped()
        XCTAssertTrue(timing.hasStop)
        XCTAssertFalse(timing.completedBeforeStop ?? true, "no completed event arrived")
        XCTAssertNil(timing.lastCompletedLeadMs)

        clock.advance(ms: 180)
        timing.markAudioSettled()
        clock.advance(ms: 20)
        timing.markHandshakeDone()

        timing.markFinalizing(snapshot: RealtimeTimingSnapshot(
            committed: true, uncommittedBytes: 9_600, currentSegmentChars: 3, completedEventCount: 0, hasCompletedSegment: false
        ))
        timing.setCommitWait(ms: 640)
        clock.advance(ms: 660)
        timing.markLLMStarted()
        clock.advance(ms: 900)
        timing.markLLMFinished()
        timing.markPasteStarted()
        clock.advance(ms: 45)
        timing.markPasteFinished()

        let record = try XCTUnwrap(timing.makeRecord(
            appVersion: "0.1.24", mode: PipelineTiming.modeRealtime, sttModel: "m", polish: true, polishModel: "p",
            audioMs: 3_412, audioBytes: 108_844, outcome: PipelineTiming.outcomePasted, failReason: nil
        ))
        XCTAssertEqual(record.startMs, 12)
        XCTAssertEqual(record.tailMs, 180)
        XCTAssertEqual(record.handshakeWaitMs, 200, "stop to handshake done, measured from the stop trigger")
        XCTAssertEqual(record.commitWaitMs, 640)
        XCTAssertEqual(record.llmMs, 900)
        XCTAssertEqual(record.pasteMs, 45)
        XCTAssertEqual(record.holdToInsertMs, 180 + 20 + 660 + 900 + 45, "stop trigger to now, tail included")
        XCTAssertEqual(record.startedAt, "2023-11-14T22:13:20Z")
        XCTAssertEqual(record.stopTrigger, "hold")
        XCTAssertEqual(record.committed, true)
        XCTAssertEqual(record.uncommittedBytesAtStop, 9_600)
        XCTAssertEqual(record.currentSegmentCharsAtStop, 3)
    }

    func testCompletedBeforeStopMeasuresLeadFromTheLastCompletedEvent() throws {
        let clock = ManualPipelineClock()
        var timing = PipelineTimingRecording(clock: clock)
        timing.begin(stopTrigger: "doubleTap")
        timing.recordRealtimeEvent("input_audio_buffer.speech_started")
        timing.recordRealtimeEvent("conversation.item.input_audio_transcription.delta")
        timing.recordRealtimeEvent("conversation.item.input_audio_transcription.delta")
        timing.recordRealtimeEvent("input_audio_buffer.speech_stopped")
        clock.advance(ms: 700)
        timing.recordRealtimeEvent("conversation.item.input_audio_transcription.completed")
        clock.advance(ms: 230)
        timing.markStopped()

        let record = try XCTUnwrap(timing.makeRecord(
            appVersion: "v", mode: PipelineTiming.modeRealtime, sttModel: "m", polish: false, polishModel: nil,
            audioMs: 0, audioBytes: 0, outcome: PipelineTiming.outcomePasted, failReason: nil
        ))
        XCTAssertEqual(record.completedBeforeStop, true)
        XCTAssertEqual(record.lastCompletedLeadMs, 230)
        XCTAssertEqual(record.events, PipelineTiming.EventCounts(speechStarted: 1, speechStopped: 1, delta: 2, completed: 1, failed: 0))
    }

    func testHTTPFallbackFlagIsNilWhenNoFallbackHappened() throws {
        let clock = ManualPipelineClock()
        var timing = PipelineTimingRecording(clock: clock)
        timing.begin(stopTrigger: "hold")
        timing.markStopped()
        clock.advance(ms: 300)
        timing.markHTTPStarted()
        clock.advance(ms: 1_200)
        timing.markHTTPFinished(fallback: false)

        let record = try XCTUnwrap(timing.makeRecord(
            appVersion: "v", mode: PipelineTiming.modeHTTP, sttModel: "m", polish: false, polishModel: nil,
            audioMs: 0, audioBytes: 0, outcome: PipelineTiming.outcomePasted, failReason: nil
        ))
        XCTAssertEqual(record.httpMs, 1_200)
        XCTAssertNil(record.httpFallback, "nil encodes as an absent key, not false")

        let json = try JSONLineSink.encode(record)
        XCTAssertFalse(json.contains("\"httpFallback\""), "absent when no fallback: \(json)")
    }

    func testSecondStopAndMarksAfterDiscardAreIgnored() throws {
        let clock = ManualPipelineClock()
        var timing = PipelineTimingRecording(clock: clock)
        timing.begin(stopTrigger: "hold")
        timing.markStopped()
        clock.advance(ms: 100)
        timing.markStopped()
        XCTAssertNil(timing.makeRecord(
            appVersion: "v", mode: "http", sttModel: "m", polish: false, polishModel: nil,
            audioMs: 0, audioBytes: 0, outcome: "pasted", failReason: nil
        )?.lastCompletedLeadMs)
        timing.markHandshakeDone()
        clock.advance(ms: 50)
        timing.markHandshakeDone()

        timing.discard()
        XCTAssertFalse(timing.hasStop)
        XCTAssertNil(timing.makeRecord(
            appVersion: "v", mode: "http", sttModel: "m", polish: false, polishModel: nil,
            audioMs: 0, audioBytes: 0, outcome: "pasted", failReason: nil
        ), "a discarded recording produces no record")
    }
}

/// Clock whose instant only moves when a test says so.
/// Measured from a fixed origin, not `ContinuousClock.now`, so real time passing between reads
/// can never leak into a recorded duration.
final class ManualPipelineClock: PipelineClock, @unchecked Sendable {
    private let origin = ContinuousClock.now
    private let elapsedMs = OSAllocatedUnfairLock(initialState: 0)

    func now() -> ContinuousClock.Instant {
        origin.advanced(by: .milliseconds(elapsedMs.withLock { $0 }))
    }

    func advance(ms: Int) {
        elapsedMs.withLock { $0 += ms }
    }
}

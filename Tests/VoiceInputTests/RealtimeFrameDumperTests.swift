import Foundation
import XCTest
@testable import VoiceInput

final class RealtimeFrameDumperTests: XCTestCase {
    func testRealtimeFrameDumpDefaultsOffAndDecodesLegacyJSON() throws {
        XCTAssertFalse(AppSettings.default.realtimeFrameDump)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(decoded.realtimeFrameDump)
    }

    func testFrameDumpWritesAllFourLineShapesAndExcludesSecretsAndAudioBytes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vi-frames-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let clock = ManualPipelineClock()
        let wallClock = Date(timeIntervalSince1970: 1_766_160_000.123)
        let dumper = RealtimeFrameDumper(directory: directory, clock: clock, wallClock: wallClock)

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.path),
            "creating a dumper must not touch disk until the first frame is written"
        )

        // Outgoing non-audio event
        await dumper.recordOutgoingEvent(type: "session.update")

        // Outgoing audio chunk (bytes only)
        clock.advance(ms: 20)
        await dumper.recordOutgoingAudio(bytes: 4_800)

        // Non-whitelisted server event containing fake secrets/headers that must NOT be persisted
        clock.advance(ms: 5)
        let sessionCreated = """
        {"type":"session.created","session":{"id":"sess_1","Authorization":"Bearer sk-test-secret-999","api_key":"sk-test-secret-999"}}
        """
        await dumper.recordIncomingEventData(Data(sessionCreated.utf8))

        // Five whitelisted server events (full payload retained)
        clock.advance(ms: 10)
        let speechStarted = #"{"type":"input_audio_buffer.speech_started","audio_start_ms":100,"item_id":"item_1"}"#
        await dumper.recordIncomingEventData(Data(speechStarted.utf8))

        clock.advance(ms: 15)
        let delta = #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_1","delta":"你"}"#
        await dumper.recordIncomingEventData(Data(delta.utf8))

        clock.advance(ms: 10)
        let speechStopped = #"{"type":"input_audio_buffer.speech_stopped","audio_end_ms":400,"item_id":"item_1"}"#
        await dumper.recordIncomingEventData(Data(speechStopped.utf8))

        clock.advance(ms: 5)
        let committed = #"{"type":"input_audio_buffer.committed","item_id":"item_1","audio":"AAAA_FAKE_AUDIO_BYTES","transcript":"SHOULD_BE_STRIPPED","previous_item_id":"prev_1"}"#
        await dumper.recordIncomingEventData(Data(committed.utf8))

        clock.advance(ms: 25)
        let completed = #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"你好"}"#
        await dumper.recordIncomingEventData(Data(completed.utf8))

        clock.advance(ms: 5)
        let failed = #"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item_2","error":{"message":"bad"}}"#
        await dumper.recordIncomingEventData(Data(failed.utf8))

        // Client decision at beginFinalizing
        clock.advance(ms: 5)
        await dumper.recordClientDecision(
            shouldCommit: true,
            shouldWait: true,
            uncommittedBytes: 9_600,
            currentSegmentChars: 3
        )

        // Outgoing commit event
        clock.advance(ms: 2)
        await dumper.recordOutgoingEvent(type: "input_audio_buffer.commit")

        let fileURL = dumper.fileURL
        XCTAssertTrue(fileURL.lastPathComponent.hasSuffix(".jsonl"))
        XCTAssertTrue(fileURL.lastPathComponent.contains("2025-12-19T16-00-00"))

        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(raw.contains("sk-test-secret-999"), "API key must never appear in frame dump")
        XCTAssertFalse(raw.contains("Authorization"), "request headers must never appear in frame dump")
        XCTAssertFalse(raw.contains("Bearer"), "bearer tokens must never appear in frame dump")
        XCTAssertFalse(raw.contains("AAAA_FAKE_AUDIO_BYTES"), "audio payload must never appear in frame dump")
        XCTAssertFalse(raw.contains("SHOULD_BE_STRIPPED"), "transcript on committed must be stripped")
        XCTAssertFalse(raw.contains("prev_1"), "extra fields on committed must be stripped")

        let objects = try raw
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line -> [String: Any] in
                try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            }
        XCTAssertEqual(objects.count, 11)

        // 0: outgoing event (type only)
        XCTAssertEqual(Set(objects[0].keys), ["t_us", "dir", "kind", "type"])
        XCTAssertEqual(objects[0]["t_us"] as? Int, 0)
        XCTAssertEqual(objects[0]["dir"] as? String, "out")
        XCTAssertEqual(objects[0]["kind"] as? String, "event")
        XCTAssertEqual(objects[0]["type"] as? String, "session.update")

        // 1: outgoing audio (bytes only)
        XCTAssertEqual(Set(objects[1].keys), ["t_us", "dir", "kind", "bytes"])
        XCTAssertEqual(objects[1]["t_us"] as? Int, 20_000)
        XCTAssertEqual(objects[1]["dir"] as? String, "out")
        XCTAssertEqual(objects[1]["kind"] as? String, "audio")
        XCTAssertEqual(objects[1]["bytes"] as? Int, 4_800)

        // 2: non-whitelisted server event (no payload)
        XCTAssertEqual(Set(objects[2].keys), ["t_us", "dir", "kind", "type"])
        XCTAssertEqual(objects[2]["t_us"] as? Int, 25_000)
        XCTAssertEqual(objects[2]["type"] as? String, "session.created")

        // 3..5: whitelisted server events retain full payload
        for index in [3, 4, 5, 7, 8] {
            XCTAssertEqual(Set(objects[index].keys), ["t_us", "dir", "kind", "type", "payload"])
            XCTAssertEqual(objects[index]["dir"] as? String, "in")
            XCTAssertEqual(objects[index]["kind"] as? String, "event")
            XCTAssertNotNil(objects[index]["payload"] as? [String: Any])
        }
        XCTAssertEqual((objects[4]["payload"] as? [String: Any])?["delta"] as? String, "你")
        XCTAssertEqual((objects[7]["payload"] as? [String: Any])?["transcript"] as? String, "你好")
        XCTAssertEqual(objects[8]["type"] as? String, "conversation.item.input_audio_transcription.failed")

        // 6: input_audio_buffer.committed retains only type and item_id in payload
        XCTAssertEqual(Set(objects[6].keys), ["t_us", "dir", "kind", "type", "payload"])
        XCTAssertEqual(objects[6]["type"] as? String, "input_audio_buffer.committed")
        let committedPayload = try XCTUnwrap(objects[6]["payload"] as? [String: Any])
        XCTAssertEqual(Set(committedPayload.keys), ["type", "item_id"])
        XCTAssertEqual(committedPayload["type"] as? String, "input_audio_buffer.committed")
        XCTAssertEqual(committedPayload["item_id"] as? String, "item_1")

        // 9: client decision at beginFinalizing
        XCTAssertEqual(Set(objects[9].keys), ["t_us", "kind", "decision"])
        XCTAssertEqual(objects[9]["t_us"] as? Int, 100_000)
        XCTAssertEqual(objects[9]["kind"] as? String, "client")
        let decision = try XCTUnwrap(objects[9]["decision"] as? [String: Any])
        XCTAssertEqual(Set(decision.keys), ["shouldCommit", "shouldWait", "uncommittedBytes", "currentSegmentChars"])
        XCTAssertEqual(decision["shouldCommit"] as? Bool, true)
        XCTAssertEqual(decision["shouldWait"] as? Bool, true)
        XCTAssertEqual(decision["uncommittedBytes"] as? Int, 9_600)
        XCTAssertEqual(decision["currentSegmentChars"] as? Int, 3)

        // 10: outgoing commit event
        XCTAssertEqual(Set(objects[10].keys), ["t_us", "dir", "kind", "type"])
        XCTAssertEqual(objects[10]["t_us"] as? Int, 102_000)
        XCTAssertEqual(objects[10]["type"] as? String, "input_audio_buffer.commit")
    }

    func testCommittedWithoutItemIDOmitsPayloadAndWithItemIDReplaysCleanly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vi-frames-commit-replay-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let dumper = RealtimeFrameDumper(directory: directory, clock: ManualPipelineClock())
        await dumper.recordOutgoingEvent(type: "session.update")
        await dumper.recordOutgoingAudio(bytes: 9_600)
        await dumper.recordIncomingEventData(Data(
            #"{"type":"input_audio_buffer.committed","item_id":"item_42","audio":"SECRET_AUDIO","transcript":"SECRET_TEXT"}"#.utf8
        ))
        await dumper.recordIncomingEventData(Data(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_42","transcript":"你好"}"#.utf8
        ))
        // A committed event with no item_id must omit payload and still strip sensitive fields.
        await dumper.recordIncomingEventData(Data(
            #"{"type":"input_audio_buffer.committed","audio":"SECRET_AUDIO_2"}"#.utf8
        ))

        let raw = try String(contentsOf: dumper.fileURL, encoding: .utf8)
        XCTAssertFalse(raw.contains("SECRET_AUDIO"))
        XCTAssertFalse(raw.contains("SECRET_TEXT"))

        let frames = try raw
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(frames.count, 5)
        XCTAssertEqual(Set(frames[4].keys), ["t_us", "dir", "kind", "type"])

        // Replay the first four frames (matched item_id commit + completed) into the accumulator.
        var accumulator = RealtimeTranscriptAccumulator()
        for frame in frames[0..<4] {
            let dir = frame["dir"] as? String
            let kind = frame["kind"] as? String
            if dir == "out", kind == "audio", let bytes = frame["bytes"] as? Int {
                accumulator.recordAppendedAudio(byteCount: bytes)
            } else if dir == "in", kind == "event", let type = frame["type"] as? String {
                let eventObject = (frame["payload"] as? [String: Any]) ?? ["type": type]
                let data = try JSONSerialization.data(withJSONObject: eventObject, options: [])
                _ = accumulator.processEventData(data)
            }
        }

        XCTAssertEqual(accumulator.pendingAnonymousCommits, 0)
        XCTAssertTrue(accumulator.pendingItemIDs.isEmpty)
        let plan = accumulator.beginFinalizing()
        XCTAssertFalse(plan.shouldCommit)
        XCTAssertFalse(plan.shouldWaitForTranscription)
        XCTAssertEqual(accumulator.fullJoinedText, "你好")
    }

    func testTwoSessionsWithSameWallClockWriteDistinctFiles() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vi-frames-collision-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fixedWallClock = Date(timeIntervalSince1970: 1_766_160_001.5)
        let first = RealtimeFrameDumper(directory: directory, wallClock: fixedWallClock)
        await first.recordOutgoingEvent(type: "session.update")

        let second = RealtimeFrameDumper(directory: directory, wallClock: fixedWallClock)
        await second.recordOutgoingEvent(type: "session.update")

        XCTAssertNotEqual(first.fileURL, second.fileURL)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.count, 2)
    }

    func testAccumulatorCountsAllFiveEventsAndLeadTimeUsesStopTrigger() {
        var accumulator = RealtimeTranscriptAccumulator()
        _ = accumulator.processEventData(Data(#"{"type":"input_audio_buffer.speech_started"}"#.utf8))
        _ = accumulator.processEventData(Data(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"i1","delta":"a"}"#.utf8))
        _ = accumulator.processEventData(Data(#"{"type":"input_audio_buffer.speech_stopped"}"#.utf8))
        _ = accumulator.processEventData(Data(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"i1","transcript":"ab"}"#.utf8))
        _ = accumulator.processEventData(Data(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"i2","error":{"message":"x"}}"#.utf8))

        XCTAssertEqual(
            accumulator.eventCounts,
            PipelineTiming.EventCounts(speechStarted: 1, speechStopped: 1, delta: 1, completed: 1, failed: 1)
        )

        let clock = ManualPipelineClock()
        var rec = PipelineTimingRecording(clock: clock)
        rec.begin(stopTrigger: "hold")
        clock.advance(ms: 100)
        let completedBefore = clock.now()
        clock.advance(ms: 40)
        rec.markStopped()
        rec.markFinalizing(snapshot: RealtimeTimingSnapshot(
            committed: false,
            uncommittedBytes: 1_200,
            currentSegmentChars: 0,
            completedEventCount: accumulator.eventCounts.completed,
            hasCompletedSegment: true,
            speechStartedEventCount: accumulator.eventCounts.speechStarted,
            speechStoppedEventCount: accumulator.eventCounts.speechStopped,
            deltaEventCount: accumulator.eventCounts.delta,
            failedEventCount: accumulator.eventCounts.failed,
            lastCompletedInstant: completedBefore
        ))
        let beforeRecord = rec.makeRecord(
            appVersion: "test",
            mode: PipelineTiming.modeRealtime,
            sttModel: "gpt-4o-transcribe",
            polish: false,
            polishModel: nil,
            audioMs: 140,
            audioBytes: 6_720,
            outcome: PipelineTiming.outcomePasted,
            failReason: nil
        )
        XCTAssertEqual(beforeRecord?.completedBeforeStop, true)
        XCTAssertEqual(beforeRecord?.lastCompletedLeadMs, 40)
        XCTAssertEqual(beforeRecord?.events, accumulator.eventCounts)

        // When completed arrives AFTER the stop trigger, completedBeforeStop must be false.
        let clock2 = ManualPipelineClock()
        var rec2 = PipelineTimingRecording(clock: clock2)
        rec2.begin(stopTrigger: "hold")
        clock2.advance(ms: 100)
        rec2.markStopped()
        clock2.advance(ms: 25)
        let completedAfter = clock2.now()
        rec2.markFinalizing(snapshot: RealtimeTimingSnapshot(
            committed: true,
            uncommittedBytes: 4_800,
            currentSegmentChars: 0,
            completedEventCount: accumulator.eventCounts.completed,
            hasCompletedSegment: true,
            speechStartedEventCount: accumulator.eventCounts.speechStarted,
            speechStoppedEventCount: accumulator.eventCounts.speechStopped,
            deltaEventCount: accumulator.eventCounts.delta,
            failedEventCount: accumulator.eventCounts.failed,
            lastCompletedInstant: completedAfter
        ))
        let afterRecord = rec2.makeRecord(
            appVersion: "test",
            mode: PipelineTiming.modeRealtime,
            sttModel: "gpt-4o-transcribe",
            polish: false,
            polishModel: nil,
            audioMs: 100,
            audioBytes: 4_800,
            outcome: PipelineTiming.outcomePasted,
            failReason: nil
        )
        XCTAssertEqual(afterRecord?.completedBeforeStop, false)
        XCTAssertNil(afterRecord?.lastCompletedLeadMs)
    }
}

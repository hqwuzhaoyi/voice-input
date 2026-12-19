import Foundation
import XCTest
@testable import VoiceInput

final class RealtimeAccumulatorReplayTests: XCTestCase {
    private struct ExpectedOutcome {
        let shouldCommit: Bool
        let shouldWaitForTranscription: Bool
        let useLegacySchema: Bool
        let fullJoinedText: String
    }

    func testReplaySyntheticFrameSessionsMatchesHandComputedExpectations() throws {
        let sessions = try loadSessions()
        XCTAssertEqual(sessions.count, 3, "fixture must cover all three required session shapes")

        // Hand-computed expectations, independent of accumulator code:
        // 0: completed segment, no uncommitted audio, no pending commit, empty currentSegment
        // 1: completed segment plus 4800 uncommitted bytes -> must commit and wait
        // 2: completed segment, zero uncommitted bytes, unfinished currentSegment "还没说完" -> no commit, must wait
        let expected: [ExpectedOutcome] = [
            ExpectedOutcome(
                shouldCommit: false,
                shouldWaitForTranscription: false,
                useLegacySchema: false,
                fullJoinedText: "你好世界"
            ),
            ExpectedOutcome(
                shouldCommit: true,
                shouldWaitForTranscription: true,
                useLegacySchema: false,
                fullJoinedText: "第一句"
            ),
            ExpectedOutcome(
                shouldCommit: false,
                shouldWaitForTranscription: true,
                useLegacySchema: false,
                fullJoinedText: "前一句还没说完"
            )
        ]

        for (index, frames) in sessions.enumerated() {
            var accumulator = RealtimeTranscriptAccumulator()
            var plan: (shouldCommit: Bool, shouldWaitForTranscription: Bool, useLegacySchema: Bool)?

            for frame in frames {
                let kind = frame["kind"] as? String
                let dir = frame["dir"] as? String

                if dir == "out", kind == "audio", let bytes = frame["bytes"] as? Int {
                    accumulator.recordAppendedAudio(byteCount: bytes)
                } else if dir == "in", kind == "event", let type = frame["type"] as? String {
                    let eventObject: [String: Any]
                    if let payload = frame["payload"] as? [String: Any] {
                        eventObject = payload
                    } else {
                        eventObject = ["type": type]
                    }
                    let data = try JSONSerialization.data(withJSONObject: eventObject, options: [])
                    _ = accumulator.processEventData(data)
                } else if kind == "client", frame["decision"] != nil {
                    plan = accumulator.beginFinalizing()
                }
            }

            let actualPlan = try XCTUnwrap(plan, "session \(index) must contain a client decision frame")
            let exp = expected[index]
            XCTAssertEqual(actualPlan.shouldCommit, exp.shouldCommit, "session \(index) shouldCommit")
            XCTAssertEqual(actualPlan.shouldWaitForTranscription, exp.shouldWaitForTranscription, "session \(index) shouldWait")
            XCTAssertEqual(actualPlan.useLegacySchema, exp.useLegacySchema, "session \(index) useLegacySchema")
            XCTAssertEqual(accumulator.fullJoinedText, exp.fullJoinedText, "session \(index) fullJoinedText")
        }
    }

    private func loadSessions() throws -> [[[String: Any]]] {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/frames-synthetic.jsonl", isDirectory: false)
        let raw = try String(contentsOf: fixtureURL, encoding: .utf8)
        var sessions: [[[String: Any]]] = []
        var current: [[String: Any]] = []

        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            if (object["dir"] as? String) == "out",
               (object["kind"] as? String) == "event",
               (object["type"] as? String) == "session.update",
               !current.isEmpty {
                sessions.append(current)
                current = []
            }
            current.append(object)
        }
        if !current.isEmpty {
            sessions.append(current)
        }
        return sessions
    }
}

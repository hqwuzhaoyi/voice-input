import Foundation

/// One dictation's stop-to-insert pipeline timings, appended as a JSON line to
/// `diagnostics/timing.jsonl` when `AppSettings.pipelineTimingExport` is on.
/// Field semantics live in the Phase 1 spec's `PipelineTiming` block; change both together.
struct PipelineTiming: Codable, Sendable, Equatable {
    struct EventCounts: Codable, Sendable, Equatable {
        var speechStarted = 0
        var speechStopped = 0
        var delta = 0
        var completed = 0
        var failed = 0
    }

    var schema: Int = 1
    var appVersion: String
    /// Wall-clock ISO8601, only used to line a record up with a session's frame dump.
    var startedAt: String
    var mode: String
    /// `true` when Realtime failed and the transcript came from the HTTP fallback.
    var httpFallback: Bool?
    var sttModel: String
    var polish: Bool
    var polishModel: String?
    var stopTrigger: String
    var startMs: Int
    var audioMs: Int
    var audioBytes: Int
    var tailMs: Int
    var handshakeWaitMs: Int?
    var committed: Bool?
    var commitWaitMs: Int?
    var completedBeforeStop: Bool?
    var lastCompletedLeadMs: Int?
    var uncommittedBytesAtStop: Int?
    var currentSegmentCharsAtStop: Int?
    var httpMs: Int?
    var llmMs: Int?
    var pasteMs: Int?
    /// Stop trigger to `deliver` returning. The headline number; includes `tailMs`.
    var holdToInsertMs: Int
    var outcome: String
    var failReason: String?
    var events: EventCounts

    static let modeRealtime = "realtime"
    static let modeHTTP = "http"
    static let outcomePasted = "pasted"
    static let outcomeCopied = "copied"
    static let outcomeFailed = "failed"
    static let outcomeCancelled = "cancelled"
}

/// Monotonic stamp source for `PipelineTimingRecording`. `ContinuousClock()` in the app;
/// tests inject a clock they advance by hand so the written milliseconds are exact.
protocol PipelineClock: Sendable {
    func now() -> ContinuousClock.Instant
}

struct ContinuousPipelineClock: PipelineClock {
    func now() -> ContinuousClock.Instant { .now }
}

/// Mutable marks collected while one dictation runs, converted to `PipelineTiming` at the end.
/// `markStopped` is when the coordinator received the stop trigger, not when audio settled,
/// so `holdToInsertMs` covers the whole wait the user feels, tail included.
struct PipelineTimingRecording {
    let clock: any PipelineClock

    init(clock: any PipelineClock) {
        self.clock = clock
    }

    private(set) var stopTrigger: String = ""
    private(set) var startedAtWallClock: Date?
    private var startInstant: ContinuousClock.Instant?
    private var stopInstant: ContinuousClock.Instant?
    private var audioSettledInstant: ContinuousClock.Instant?
    private var lastCompletedInstant: ContinuousClock.Instant?
    private var httpStartInstant: ContinuousClock.Instant?
    private var llmStartInstant: ContinuousClock.Instant?
    private var pasteStartInstant: ContinuousClock.Instant?
    private(set) var startMs: Int = 0

    /// True once a stop trigger was recorded, so a record is worth writing.
    var hasStop: Bool { stopInstant != nil }

    /// Drops every mark; called after a record is written or when a start never reached recording.
    mutating func discard() {
        self = PipelineTimingRecording(clock: clock)
    }

    private(set) var handshakeWaitMs: Int?
    private(set) var committed: Bool?
    private(set) var commitWaitMs: Int?
    private(set) var completedBeforeStop: Bool?
    private(set) var lastCompletedLeadMs: Int?
    private(set) var uncommittedBytesAtStop: Int?
    private(set) var currentSegmentCharsAtStop: Int?
    private(set) var httpMs: Int?
    private(set) var llmMs: Int?
    private(set) var pasteMs: Int?
    private(set) var httpFallback = false
    private(set) var eventCounts = PipelineTiming.EventCounts()

    /// True between the start trigger and the stop trigger.
    var isRunning: Bool { startInstant != nil && stopInstant == nil }

    /// Call when the start trigger (key down or double tap) is received.
    mutating func begin(stopTrigger: String, wallClock: Date = Date()) {
        self = PipelineTimingRecording(clock: clock)
        self.stopTrigger = stopTrigger
        startedAtWallClock = wallClock
        startInstant = clock.now()
    }

    mutating func markRecordingStarted() {
        guard let startInstant else { return }
        startMs = Self.ms(from: startInstant, to: clock.now())
    }

    /// Call the moment the stop trigger reaches the coordinator.
    mutating func markStopped() {
        guard stopInstant == nil else { return }
        let now = clock.now()
        stopInstant = now
        if let lastCompletedInstant {
            completedBeforeStop = true
            lastCompletedLeadMs = Self.ms(from: lastCompletedInstant, to: now)
        } else {
            completedBeforeStop = false
            lastCompletedLeadMs = nil
        }
    }

    mutating func markAudioSettled() {
        audioSettledInstant = clock.now()
    }

    mutating func markHandshakeDone() {
        guard let stopInstant, handshakeWaitMs == nil else { return }
        handshakeWaitMs = Self.ms(from: stopInstant, to: clock.now())
    }

    /// Takes the session's `timingSnapshot`, captured when finalizing begins right after the stop trigger.
    mutating func markFinalizing(snapshot: RealtimeTimingSnapshot) {
        committed = snapshot.committed
        uncommittedBytesAtStop = snapshot.uncommittedBytes
        currentSegmentCharsAtStop = snapshot.currentSegmentChars
        eventCounts = Self.eventCounts(from: snapshot)
        if let lastCompleted = snapshot.lastCompletedInstant, let stopInstant {
            if lastCompleted <= stopInstant {
                completedBeforeStop = true
                lastCompletedLeadMs = Self.ms(from: lastCompleted, to: stopInstant)
            } else {
                completedBeforeStop = false
                lastCompletedLeadMs = nil
            }
        }
    }

    /// Updates only the cumulative Realtime event counts after `commitAndFinish` returns.
    mutating func updateEvents(from snapshot: RealtimeTimingSnapshot) {
        eventCounts = Self.eventCounts(from: snapshot)
    }

    private static func eventCounts(from snapshot: RealtimeTimingSnapshot) -> PipelineTiming.EventCounts {
        PipelineTiming.EventCounts(
            speechStarted: snapshot.speechStartedEventCount,
            speechStopped: snapshot.speechStoppedEventCount,
            delta: snapshot.deltaEventCount,
            completed: snapshot.completedEventCount,
            failed: snapshot.failedEventCount
        )
    }

    mutating func setCommitWait(ms: Int) {
        commitWaitMs = ms
    }

    mutating func markHTTPStarted() {
        guard httpStartInstant == nil else { return }
        httpStartInstant = clock.now()
    }

    mutating func markHTTPFinished(fallback: Bool) {
        guard let httpStartInstant, httpMs == nil else { return }
        httpMs = Self.ms(from: httpStartInstant, to: clock.now())
        httpFallback = fallback
    }

    mutating func markLLMStarted() {
        llmStartInstant = clock.now()
    }

    mutating func markLLMFinished() {
        guard let llmStartInstant, llmMs == nil else { return }
        llmMs = Self.ms(from: llmStartInstant, to: clock.now())
    }

    mutating func markPasteStarted() {
        pasteStartInstant = clock.now()
    }

    mutating func markPasteFinished() {
        guard let pasteStartInstant, pasteMs == nil else { return }
        pasteMs = Self.ms(from: pasteStartInstant, to: clock.now())
    }

    mutating func recordRealtimeEvent(_ type: String) {
        switch type {
        case "input_audio_buffer.speech_started": eventCounts.speechStarted += 1
        case "input_audio_buffer.speech_stopped": eventCounts.speechStopped += 1
        case "conversation.item.input_audio_transcription.delta": eventCounts.delta += 1
        case "conversation.item.input_audio_transcription.completed":
            eventCounts.completed += 1
            lastCompletedInstant = clock.now()
        case "conversation.item.input_audio_transcription.failed": eventCounts.failed += 1
        default: break
        }
    }

    /// Builds the exportable record. `holdToInsertMs` runs from the stop trigger to now,
    /// so call it right after `deliver` returns. Returns nil when no stop was recorded.
    func makeRecord(
        appVersion: String,
        mode: String,
        sttModel: String,
        polish: Bool,
        polishModel: String?,
        audioMs: Int,
        audioBytes: Int,
        outcome: String,
        failReason: String?
    ) -> PipelineTiming? {
        guard let stopInstant else { return nil }
        let now = clock.now()
        return PipelineTiming(
            schema: 1,
            appVersion: appVersion,
            startedAt: Self.iso(startedAtWallClock ?? Date()),
            mode: mode,
            httpFallback: httpFallback ? true : nil,
            sttModel: sttModel,
            polish: polish,
            polishModel: polishModel,
            stopTrigger: stopTrigger,
            startMs: startMs,
            audioMs: audioMs,
            audioBytes: audioBytes,
            tailMs: audioSettledInstant.map { Self.ms(from: stopInstant, to: $0) } ?? 0,
            handshakeWaitMs: handshakeWaitMs,
            committed: committed,
            commitWaitMs: commitWaitMs,
            completedBeforeStop: completedBeforeStop,
            lastCompletedLeadMs: lastCompletedLeadMs,
            uncommittedBytesAtStop: uncommittedBytesAtStop,
            currentSegmentCharsAtStop: currentSegmentCharsAtStop,
            httpMs: httpMs,
            llmMs: llmMs,
            pasteMs: pasteMs,
            holdToInsertMs: Self.ms(from: stopInstant, to: now),
            outcome: outcome,
            failReason: failReason,
            events: eventCounts
        )
    }

    static func ms(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        let c = start.duration(to: end).components
        return Int(Int64(c.seconds) * 1000 + c.attoseconds / 1_000_000_000_000_000)
    }

    static func iso(_ date: Date) -> String {
        // Built per call: ISO8601DateFormatter is not Sendable, and this runs once per dictation.
        ISO8601DateFormatter().string(from: date)
    }
}

/// Appends one JSON object per line to a `.jsonl` file.
/// A no-op sink with no file URL keeps the "switch off writes nothing" rule in one place.
struct JSONLineSink: Sendable {
    let fileURL: URL?

    /// Returns the text that would be written, for callers that only need the encoding.
    static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        guard let line = String(data: data, encoding: .utf8) else {
            throw VoiceInputError.storageError("无法编码诊断记录。")
        }
        return line + "\n"
    }

    func append<T: Encodable>(_ value: T) {
        guard let fileURL else { return }
        do {
            let line = try Self.encode(value)
            let manager = FileManager.default
            try manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
            } else {
                try Data(line.utf8).write(to: fileURL, options: .atomic)
            }
        } catch {
            // Diagnostics must never break dictation.
        }
    }
}

/// Default `Application Support/VoiceInput/diagnostics/` locations, matching `HistoryStore`.
enum DiagnosticsFiles {
    static func directory(appSupport: URL? = nil) -> URL {
        let base = appSupport
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("VoiceInput", isDirectory: true)
            .appendingPathComponent("diagnostics", isDirectory: true)
    }

    static func timingFile(in directory: URL) -> URL {
        directory.appendingPathComponent("timing.jsonl", isDirectory: false)
    }

    static func framesDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("frames", isDirectory: true)
    }
}

import Foundation

/// Factory/client for opening `GET /v1/realtime?intent=transcription` streaming transcription sessions.
final class RealtimeTranscriptionClient: RealtimeTranscriptionClientProtocol, Sendable {
    static let defaultTranscriptionModel = "gpt-4o-transcribe"

    private let session: URLSession
    private let frameDumpDirectory: URL?
    private let clock: any PipelineClock

    init(
        session: URLSession = .shared,
        frameDumpDirectory: URL? = nil,
        clock: any PipelineClock = ContinuousPipelineClock()
    ) {
        self.session = session
        self.frameDumpDirectory = frameDumpDirectory
        self.clock = clock
    }

    /// Resolves configured Realtime model IDs into a pure transcription model,
    /// migrating legacy conversational `gpt-realtime-*` presets to `gpt-4o-transcribe`.
    static func resolvedTranscriptionModel(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.lowercased().hasPrefix("gpt-realtime") else {
            return defaultTranscriptionModel
        }
        return trimmed
    }

    /// Converts an HTTP/HTTPS gateway base URL into a `ws://` or `wss://` Realtime transcription endpoint URL.
    static func buildWebSocketURL(baseURL rawBaseURL: String, model: String = defaultTranscriptionModel) throws -> URL {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              let host = components.host,
              !host.isEmpty
        else {
            throw VoiceInputError.invalidGatewayURL(rawBaseURL)
        }

        switch rawScheme {
        case "https", "wss":
            components.scheme = "wss"
        case "http", "ws":
            components.scheme = "ws"
        default:
            throw VoiceInputError.invalidGatewayURL(rawBaseURL)
        }

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/v1" {
            path = ""
        } else if path.hasSuffix("/v1") {
            path.removeLast(3)
        }
        components.path = "\(path)/v1/realtime"
        components.fragment = nil
        components.queryItems = [URLQueryItem(name: "intent", value: "transcription")]

        guard let url = components.url else {
            throw VoiceInputError.invalidGatewayURL(rawBaseURL)
        }
        return url
    }

    func openSession(settings: AppSettings, apiKey: String?) async throws -> any RealtimeTranscriptionSessionProtocol {
        let wsURL = try Self.buildWebSocketURL(
            baseURL: settings.gatewayBaseURL,
            model: settings.realtimeModel
        )

        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 15

        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }

        let task = session.webSocketTask(with: request)
        let frameDumper: RealtimeFrameDumper?
        if settings.realtimeFrameDump {
            let directory = frameDumpDirectory ?? DiagnosticsFiles.framesDirectory(in: DiagnosticsFiles.directory())
            frameDumper = RealtimeFrameDumper(directory: directory, clock: clock)
        } else {
            frameDumper = nil
        }
        let realtimeSession = RealtimeTranscriptionSession(
            webSocketTask: task,
            settings: settings,
            frameDumper: frameDumper,
            clock: clock
        )
        try await realtimeSession.start()
        return realtimeSession
    }
}

// MARK: - Realtime Event Parser & Accumulator (Testable Pure State)

/// Pure state machine that parses OpenAI Realtime transcription (GA & Beta) JSON events,
/// tracks uncommitted PCM byte count and pending committed `item_id`s, preserves segment order,
/// and produces `RealtimeTranscriptEvent` outputs + protocol actions.
struct RealtimeTranscriptAccumulator: Sendable {
    enum Action: Equatable, Sendable {
        case emit(RealtimeTranscriptEvent)
        case retryWithLegacySchema
        case resolveFinalize
        case failFinalize(String)
    }

    private(set) var itemOrder: [String] = []
    private(set) var partialTextByItem: [String: String] = [:]
    private(set) var completedTextByItem: [String: String] = [:]
    private(set) var pendingItemIDs: Set<String> = []
    private(set) var pendingAnonymousCommits: Int = 0
    private(set) var awaitingManualCommit: Bool = false

    private(set) var committedSegments: [String] = []
    private(set) var currentSegment: String = ""
    private(set) var uncommittedBytes: Int = 0
    private(set) var isFinalizing: Bool = false
    private(set) var useLegacySchema: Bool = false
    private(set) var didRetryLegacySchema: Bool = false
    /// Counts of Realtime server events observed by this accumulator.
    private(set) var eventCounts = PipelineTiming.EventCounts()
    /// Number of `conversation.item.input_audio_transcription.completed` events handled.
    var completedCount: Int { eventCounts.completed }

    mutating func recordAppendedAudio(byteCount: Int) {
        guard byteCount > 0 else { return }
        uncommittedBytes += byteCount
    }

    mutating func beginFinalizing() -> (shouldCommit: Bool, shouldWaitForTranscription: Bool, useLegacySchema: Bool) {
        isFinalizing = true
        let shouldCommit = uncommittedBytes >= 4_800
        awaitingManualCommit = shouldCommit
        let shouldWait = shouldCommit || !pendingItemIDs.isEmpty || pendingAnonymousCommits > 0 || !currentSegment.isEmpty
        return (shouldCommit, shouldWait, useLegacySchema)
    }

    var fullJoinedText: String {
        if !itemOrder.isEmpty {
            let orderedSegments = itemOrder.compactMap { itemID -> String? in
                let text = completedTextByItem[itemID] ?? partialTextByItem[itemID] ?? ""
                return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
            }
            return Self.join(committedSegments: orderedSegments + committedSegments, currentSegment: currentSegment)
        }
        return Self.join(committedSegments: committedSegments, currentSegment: currentSegment)
    }

    mutating func processEventData(_ data: Data) -> [Action] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            return []
        }

        switch type {
        case "session.created",
             "session.updated",
             "transcription_session.created",
             "transcription_session.updated":
            return [.emit(.connected)]

        case "input_audio_buffer.committed":
            uncommittedBytes = 0
            awaitingManualCommit = false
            if let itemID = object["item_id"] as? String, !itemID.isEmpty {
                registerItemIDIfNeeded(itemID)
                if completedTextByItem[itemID] == nil {
                    pendingItemIDs.insert(itemID)
                }
            } else {
                pendingAnonymousCommits += 1
            }
            return []

        case "input_audio_buffer.speech_started":
            eventCounts.speechStarted += 1
            return []

        case "input_audio_buffer.speech_stopped":
            eventCounts.speechStopped += 1
            return []

        case "conversation.item.input_audio_transcription.delta":
            eventCounts.delta += 1
            guard let delta = object["delta"] as? String, !delta.isEmpty else {
                return []
            }
            if let itemID = object["item_id"] as? String, !itemID.isEmpty {
                registerItemIDIfNeeded(itemID)
                partialTextByItem[itemID, default: ""] += delta
            } else {
                currentSegment += delta
            }
            return [
                .emit(.delta(delta)),
                .emit(.partialReplace(fullJoinedText))
            ]

        case "conversation.item.input_audio_transcription.completed":
            eventCounts.completed += 1
            let transcript = object["transcript"] as? String
            if let itemID = object["item_id"] as? String, !itemID.isEmpty {
                registerItemIDIfNeeded(itemID)
                let chosen: String
                if let transcript, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    chosen = transcript
                } else {
                    chosen = partialTextByItem[itemID] ?? ""
                }
                completedTextByItem[itemID] = chosen
                partialTextByItem.removeValue(forKey: itemID)
                pendingItemIDs.remove(itemID)
            } else {
                pendingAnonymousCommits = max(0, pendingAnonymousCommits - 1)
                let chosen: String
                if let transcript, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    chosen = transcript
                } else {
                    chosen = currentSegment
                }
                currentSegment = ""
                if !chosen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    committedSegments.append(chosen)
                }
            }

            var actions: [Action] = [.emit(.partialReplace(fullJoinedText))]
            if isFinalizing && !awaitingManualCommit && pendingItemIDs.isEmpty && pendingAnonymousCommits == 0 {
                actions.append(.resolveFinalize)
            }
            return actions

        case "conversation.item.input_audio_transcription.failed":
            eventCounts.failed += 1
            let errorDict = object["error"] as? [String: Any]
            let rawMsg = ((errorDict?["message"] as? String) ?? "Realtime 转写失败")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayMessage = rawMsg.isEmpty ? "Realtime 转写失败" : rawMsg

            if let itemID = object["item_id"] as? String, !itemID.isEmpty {
                pendingItemIDs.remove(itemID)
            } else {
                pendingAnonymousCommits = max(0, pendingAnonymousCommits - 1)
            }

            if isFinalizing {
                if !awaitingManualCommit && pendingItemIDs.isEmpty && pendingAnonymousCommits == 0 {
                    if !fullJoinedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return [.resolveFinalize]
                    }
                    return [.emit(.error(displayMessage)), .failFinalize(displayMessage)]
                }
                return []
            }
            return [.emit(.error(displayMessage))]

        case "error":
            return handleServerError(object)

        default:
            return []
        }
    }

    private mutating func registerItemIDIfNeeded(_ itemID: String) {
        if !itemOrder.contains(itemID) {
            itemOrder.append(itemID)
        }
    }

    private mutating func handleServerError(_ object: [String: Any]) -> [Action] {
        let errorDict = object["error"] as? [String: Any]
        let code = (errorDict?["code"] as? String) ?? ""
        let param = (errorDict?["param"] as? String) ?? ""
        let message = ((errorDict?["message"] as? String) ?? "Realtime 服务返回未知错误")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Benign commit-empty race during finalize when VAD already committed the buffer.
        if isFinalizing && (code == "input_audio_buffer_commit_empty" || message.localizedCaseInsensitiveContains("buffer too small")) {
            awaitingManualCommit = false
            if pendingItemIDs.isEmpty && pendingAnonymousCommits == 0 {
                return [.resolveFinalize]
            }
            return []
        }

        // Initial GA session.update schema rejection -> fall back to legacy transcription_session.update schema.
        if !useLegacySchema && !didRetryLegacySchema && Self.isGASchemaRejection(code: code, param: param, message: message) {
            useLegacySchema = true
            didRetryLegacySchema = true
            return [.retryWithLegacySchema]
        }

        let displayMessage = message.isEmpty ? "Realtime 服务返回未知错误" : message
        var actions: [Action] = [.emit(.error(displayMessage))]
        if isFinalizing {
            actions.append(.failFinalize(displayMessage))
        }
        return actions
    }

    static func isGASchemaRejection(code: String, param: String, message: String) -> Bool {
        let lowerParam = param.lowercased()
        let lowerMessage = message.lowercased()
        let lowerCode = code.lowercased()

        let gaFields = ["session.type", "audio.input", "session.audio"]
        if gaFields.contains(where: { lowerParam.contains($0) || lowerMessage.contains($0) }) {
            return true
        }
        if lowerCode == "unknown_parameter" && (lowerParam == "audio" || lowerMessage.contains("'audio'") || lowerMessage.contains("\"audio\"") || lowerMessage.contains("type")) {
            return true
        }
        return false
    }

    static func join(committedSegments: [String], currentSegment: String) -> String {
        var result = ""
        for segment in committedSegments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
            } else if needsSpaceBetween(result, trimmed) {
                result += " " + trimmed
            } else {
                result += trimmed
            }
        }

        guard !currentSegment.isEmpty else {
            return result
        }

        if result.isEmpty {
            return currentSegment.trimmingCharacters(in: .whitespaces)
        }

        let leadingTrimmedCurrent = String(currentSegment.drop(while: { $0.isWhitespace }))
        guard !leadingTrimmedCurrent.isEmpty else {
            return result
        }

        if needsSpaceBetween(result, leadingTrimmedCurrent) {
            return result + " " + leadingTrimmedCurrent
        }
        return result + leadingTrimmedCurrent
    }

    private static func needsSpaceBetween(_ lhs: String, _ rhs: String) -> Bool {
        guard let last = lhs.last, let first = rhs.first else {
            return false
        }
        guard last.isASCII, first.isASCII else {
            return false
        }
        let lhsWordOrPunct = last.isLetter || last.isNumber || ".!?,;:".contains(last)
        let rhsWord = first.isLetter || first.isNumber
        return lhsWordOrPunct && rhsWord
    }
}

// MARK: - Active Realtime WebSocket Session

final class RealtimeTranscriptionSession: RealtimeTranscriptionSessionProtocol, @unchecked Sendable {
    let events: AsyncStream<RealtimeTranscriptEvent>

    private let continuation: AsyncStream<RealtimeTranscriptEvent>.Continuation
    private let webSocketTask: URLSessionWebSocketTask
    private let settings: AppSettings
    private let frameDumper: RealtimeFrameDumper?
    private let state: RealtimeSessionState

    init(
        webSocketTask: URLSessionWebSocketTask,
        settings: AppSettings,
        frameDumper: RealtimeFrameDumper? = nil,
        clock: any PipelineClock = ContinuousPipelineClock()
    ) {
        self.webSocketTask = webSocketTask
        self.settings = settings
        self.frameDumper = frameDumper
        self.state = RealtimeSessionState(clock: clock)
        let (stream, continuation) = AsyncStream<RealtimeTranscriptEvent>.makeStream()
        self.events = stream
        self.continuation = continuation
    }

    func start() async throws {
        webSocketTask.resume()

        let receiveTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runReceiveLoop()
        }
        await state.setReceiveTask(receiveTask)

        let gaPayload = try Self.buildSessionUpdateJSON(settings: settings, legacySchema: false)
        do {
            try await webSocketTask.send(.string(gaPayload))
            await frameDumper?.recordOutgoingEvent(type: "session.update")
        } catch {
            await cancel()
            throw VoiceInputError.realtimeConnectionFailed(error.localizedDescription)
        }
    }

    func sendAudioChunk(_ pcm16Data: Data) async throws {
        guard !pcm16Data.isEmpty else { return }
        let canSend = await state.canSendAudio()
        guard canSend else { return }

        let payload = try Self.buildAudioAppendJSON(pcm16Data: pcm16Data)
        do {
            try await webSocketTask.send(.string(payload))
            await state.recordAppendedAudio(byteCount: pcm16Data.count)
            await frameDumper?.recordOutgoingAudio(bytes: pcm16Data.count)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VoiceInputError.realtimeConnectionFailed(error.localizedDescription)
        }
    }

    func commitAndFinish() async throws -> String {
        let finalized = await state.beginFinalizingWithMetrics()
        let plan = finalized.plan
        await frameDumper?.recordClientDecision(
            shouldCommit: plan.shouldCommit,
            shouldWait: plan.shouldWaitForTranscription,
            uncommittedBytes: finalized.uncommittedBytes,
            currentSegmentChars: finalized.currentSegmentChars
        )

        if plan.shouldCommit {
            do {
                let commitPayload = try Self.buildJSONString(["type": "input_audio_buffer.commit"])
                try await webSocketTask.send(.string(commitPayload))
                await frameDumper?.recordOutgoingEvent(type: "input_audio_buffer.commit")
            } catch is CancellationError {
                await cleanupTransport()
                throw CancellationError()
            } catch {
                await cleanupTransport()
                throw VoiceInputError.realtimeConnectionFailed(error.localizedDescription)
            }
        }

        var finalizeErrorMessage: String?
        if plan.shouldWaitForTranscription {
            do {
                try await waitForResponseCompletionWithTimeout(seconds: 8)
            } catch let error as VoiceInputError {
                if case .realtimeConnectionFailed(let msg) = error {
                    finalizeErrorMessage = msg
                } else {
                    finalizeErrorMessage = error.localizedDescription
                }
            } catch is CancellationError {
                await cleanupTransport()
                throw CancellationError()
            } catch {
                finalizeErrorMessage = error.localizedDescription
            }
        }

        let finalText = await state.finishAndSnapshotText()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        await cleanupTransport()

        if let finalizeErrorMessage, finalText.isEmpty {
            continuation.finish()
            throw VoiceInputError.realtimeConnectionFailed(finalizeErrorMessage)
        }

        guard !finalText.isEmpty else {
            continuation.finish()
            throw VoiceInputError.emptyTranscript
        }

        continuation.yield(.completed(finalText))
        continuation.finish()
        return finalText
    }

    func cancel() async {
        let receiveTask = await state.markClosed()
        receiveTask?.cancel()
        webSocketTask.cancel(with: .normalClosure, reason: nil)
        continuation.finish()
    }

    var timingSnapshot: RealtimeTimingSnapshot {
        get async { await state.timingSnapshot() }
    }

    // MARK: - Receive Loop & Waiters

    private func runReceiveLoop() async {
        while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await webSocketTask.receive()
            } catch {
                let outcome = await state.handleTransportFailure(error.localizedDescription)
                switch outcome {
                case .ignore:
                    break
                case .emitError(let msg):
                    continuation.yield(.error(msg))
                    continuation.finish()
                }
                return
            }

            let data: Data
            switch message {
            case .string(let text):
                data = Data(text.utf8)
            case .data(let binary):
                data = binary
            @unknown default:
                continue
            }

            await frameDumper?.recordIncomingEventData(data)
            let actions = await state.processEventData(data)
            for action in actions {
                switch action {
                case .emit(let event):
                    continuation.yield(event)
                case .retryWithLegacySchema:
                    await sendLegacySessionUpdate()
                case .resolveFinalize:
                    await state.resolveFinalizeWaiter(with: .success(()))
                case .failFinalize(let msg):
                    await state.resolveFinalizeWaiter(with: .failure(VoiceInputError.realtimeConnectionFailed(msg)))
                }
            }
        }
    }

    private func sendLegacySessionUpdate() async {
        do {
            let legacyPayload = try Self.buildSessionUpdateJSON(settings: settings, legacySchema: true)
            try await webSocketTask.send(.string(legacyPayload))
            await frameDumper?.recordOutgoingEvent(type: "transcription_session.update")
        } catch {
            let msg = error.localizedDescription
            continuation.yield(.error(msg))
            await state.resolveFinalizeWaiter(with: .failure(VoiceInputError.realtimeConnectionFailed(msg)))
        }
    }

    private func waitForResponseCompletionWithTimeout(seconds: Int) async throws {
        let timeoutTask = Task { [state] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await state.resolveFinalizeWaiter(with: .success(()))
        }
        defer { timeoutTask.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                Task { [state] in
                    await state.installFinalizeWaiter(cont)
                }
            }
        } onCancel: {
            Task { [state] in
                await state.resolveFinalizeWaiter(with: .failure(CancellationError()))
            }
        }
    }

    private func cleanupTransport() async {
        let receiveTask = await state.markClosed()
        receiveTask?.cancel()
        webSocketTask.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - JSON Payloads

    static func buildSessionUpdateJSON(settings: AppSettings, legacySchema: Bool) throws -> String {
        let model = RealtimeTranscriptionClient.resolvedTranscriptionModel(from: settings.realtimeModel)
        var transcriptionConfig: [String: Any] = [
            "model": model
        ]
        if let lang = settings.language.sttParameter {
            transcriptionConfig["language"] = lang
        }
        if let sttPrompt = settings.effectiveSTTPrompt {
            transcriptionConfig["prompt"] = sttPrompt
        }

        let turnDetection: [String: Any] = [
            "type": "server_vad",
            "threshold": 0.5,
            "prefix_padding_ms": 300,
            "silence_duration_ms": 450
        ]

        if legacySchema {
            return try buildJSONString([
                "type": "transcription_session.update",
                "session": [
                    "input_audio_format": "pcm16",
                    "input_audio_transcription": transcriptionConfig,
                    "turn_detection": turnDetection
                ]
            ])
        }

        return try buildJSONString([
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": 24_000
                        ],
                        "transcription": transcriptionConfig,
                        "turn_detection": turnDetection
                    ]
                ]
            ]
        ])
    }

    static func buildAudioAppendJSON(pcm16Data: Data) throws -> String {
        try buildJSONString([
            "type": "input_audio_buffer.append",
            "audio": pcm16Data.base64EncodedString()
        ])
    }

    private static func buildJSONString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let string = String(data: data, encoding: .utf8) else {
            throw VoiceInputError.realtimeConnectionFailed("无法序列化 Realtime JSON 消息。")
        }
        return string
    }
}

// MARK: - Realtime Frame Dumper (Diagnostics, Default Off)

/// Writes one JSON line per Realtime session frame/decision into
/// `<directory>/<ISO timestamp>.jsonl` when `AppSettings.realtimeFrameDump` is enabled.
///
/// Audio bytes, API keys, and request headers are never passed in or written out.
actor RealtimeFrameDumper {
    static let retainedPayloadEventTypes: Set<String> = [
        "conversation.item.input_audio_transcription.delta",
        "conversation.item.input_audio_transcription.completed",
        "conversation.item.input_audio_transcription.failed",
        "input_audio_buffer.speech_started",
        "input_audio_buffer.speech_stopped"
    ]

    nonisolated let fileURL: URL

    private let clock: any PipelineClock
    private let openedAt: ContinuousClock.Instant
    private let directory: URL
    private var prepared = false
    private var writeFailed = false

    init(
        directory: URL,
        clock: any PipelineClock = ContinuousPipelineClock(),
        wallClock: Date = Date()
    ) {
        self.directory = directory
        self.clock = clock
        self.openedAt = clock.now()
        self.fileURL = Self.makeSessionFileURL(in: directory, wallClock: wallClock)
    }

    func recordOutgoingAudio(bytes: Int) {
        writeLine([
            "t_us": elapsedMicroseconds(),
            "dir": "out",
            "kind": "audio",
            "bytes": bytes
        ])
    }

    func recordOutgoingEvent(type: String) {
        writeLine([
            "t_us": elapsedMicroseconds(),
            "dir": "out",
            "kind": "event",
            "type": type
        ])
    }

    func recordIncomingEventData(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            return
        }

        var line: [String: Any] = [
            "t_us": elapsedMicroseconds(),
            "dir": "in",
            "kind": "event",
            "type": type
        ]
        if Self.retainedPayloadEventTypes.contains(type) {
            line["payload"] = object
        } else if type == "input_audio_buffer.committed",
                  let itemID = object["item_id"] as? String,
                  !itemID.isEmpty {
            line["payload"] = [
                "type": type,
                "item_id": itemID
            ]
        }
        writeLine(line)
    }

    func recordClientDecision(
        shouldCommit: Bool,
        shouldWait: Bool,
        uncommittedBytes: Int,
        currentSegmentChars: Int
    ) {
        writeLine([
            "t_us": elapsedMicroseconds(),
            "kind": "client",
            "decision": [
                "shouldCommit": shouldCommit,
                "shouldWait": shouldWait,
                "uncommittedBytes": uncommittedBytes,
                "currentSegmentChars": currentSegmentChars
            ]
        ])
    }

    private func elapsedMicroseconds() -> Int64 {
        let components = openedAt.duration(to: clock.now()).components
        let secondsPart = components.seconds.multipliedReportingOverflow(by: 1_000_000)
        if secondsPart.overflow {
            return components.seconds < 0 ? 0 : Int64.max
        }
        let micros = secondsPart.partialValue + components.attoseconds / 1_000_000_000_000
        return max(0, micros)
    }

    private func writeLine(_ object: [String: Any]) {
        guard !writeFailed else { return }
        guard JSONSerialization.isValidJSONObject(object),
              var encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else {
            return
        }
        encoded.append(0x0A)

        do {
            if !prepared {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                prepared = true
            }
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: encoded)
            } else {
                try encoded.write(to: fileURL, options: .atomic)
            }
        } catch {
            // Diagnostics are best-effort; never interrupt dictation if disk writes fail.
            writeFailed = true
        }
    }

    private static func makeSessionFileURL(in directory: URL, wallClock: Date) -> URL {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stem = formatter.string(from: wallClock).replacingOccurrences(of: ":", with: "-")
        var candidate = directory.appendingPathComponent("\(stem).jsonl", isDirectory: false)
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stem)-\(suffix).jsonl", isDirectory: false)
            suffix += 1
        }
        return candidate
    }
}

// MARK: - Internal Thread-Safe Actor

private actor RealtimeSessionState {
    enum TransportFailureOutcome {
        case ignore
        case emitError(String)
    }

    struct FinalizeMetrics: Sendable {
        let plan: (shouldCommit: Bool, shouldWaitForTranscription: Bool, useLegacySchema: Bool)
        let uncommittedBytes: Int
        let currentSegmentChars: Int
    }

    private let clock: any PipelineClock
    private var accumulator = RealtimeTranscriptAccumulator()
    private var receiveTask: Task<Void, Never>?
    private var finalizeWaiter: CheckedContinuation<Void, Error>?
    private var isClosed = false
    private var pendingFinalizeResult: Result<Void, Error>?
    private var lastCompletedInstant: ContinuousClock.Instant?

    init(clock: any PipelineClock = ContinuousPipelineClock()) {
        self.clock = clock
    }

    func setReceiveTask(_ task: Task<Void, Never>) {
        if isClosed {
            task.cancel()
        } else {
            receiveTask = task
        }
    }

    func canSendAudio() -> Bool {
        !isClosed && !accumulator.isFinalizing
    }

    func recordAppendedAudio(byteCount: Int) {
        accumulator.recordAppendedAudio(byteCount: byteCount)
    }

    func beginFinalizingWithMetrics() -> FinalizeMetrics {
        let uncommittedBytes = accumulator.uncommittedBytes
        let currentSegmentChars = accumulator.currentSegment.count
        let plan = accumulator.beginFinalizing()
        return FinalizeMetrics(
            plan: plan,
            uncommittedBytes: uncommittedBytes,
            currentSegmentChars: currentSegmentChars
        )
    }

    func processEventData(_ data: Data) -> [RealtimeTranscriptAccumulator.Action] {
        let beforeCompleted = accumulator.eventCounts.completed
        let actions = accumulator.processEventData(data)
        if accumulator.eventCounts.completed > beforeCompleted {
            lastCompletedInstant = clock.now()
        }
        return actions
    }

    func installFinalizeWaiter(_ continuation: CheckedContinuation<Void, Error>) {
        if let result = pendingFinalizeResult {
            pendingFinalizeResult = nil
            continuation.resume(with: result)
            return
        }
        if isClosed {
            continuation.resume(returning: ())
            return
        }
        finalizeWaiter = continuation
    }

    func resolveFinalizeWaiter(with result: Result<Void, Error>) {
        if let waiter = finalizeWaiter {
            finalizeWaiter = nil
            waiter.resume(with: result)
        } else if accumulator.isFinalizing {
            pendingFinalizeResult = result
        }
    }

    func finishAndSnapshotText() -> String {
        accumulator.fullJoinedText
    }

    func timingSnapshot() -> RealtimeTimingSnapshot {
        RealtimeTimingSnapshot(
            committed: accumulator.isFinalizing ? accumulator.awaitingManualCommit : accumulator.uncommittedBytes >= 4_800,
            uncommittedBytes: accumulator.uncommittedBytes,
            currentSegmentChars: accumulator.currentSegment.count,
            completedEventCount: accumulator.completedCount,
            hasCompletedSegment: accumulator.completedCount > 0,
            speechStartedEventCount: accumulator.eventCounts.speechStarted,
            speechStoppedEventCount: accumulator.eventCounts.speechStopped,
            deltaEventCount: accumulator.eventCounts.delta,
            failedEventCount: accumulator.eventCounts.failed,
            lastCompletedInstant: lastCompletedInstant
        )
    }

    func handleTransportFailure(_ message: String) -> TransportFailureOutcome {
        if isClosed {
            return .ignore
        }
        if accumulator.isFinalizing {
            if accumulator.fullJoinedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolveFinalizeWaiter(with: .failure(VoiceInputError.realtimeConnectionFailed(message)))
            } else {
                resolveFinalizeWaiter(with: .success(()))
            }
            return .ignore
        }
        return .emitError(message)
    }

    func markClosed() -> Task<Void, Never>? {
        isClosed = true
        if let waiter = finalizeWaiter {
            finalizeWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
        let task = receiveTask
        receiveTask = nil
        return task
    }
}

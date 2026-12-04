import Foundation

/// Factory/client for opening `GET /v1/realtime` streaming transcription sessions.
final class RealtimeTranscriptionClient: RealtimeTranscriptionClientProtocol, Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Converts an HTTP/HTTPS gateway base URL into a `ws://` or `wss://` Realtime endpoint URL.
    static func buildWebSocketURL(baseURL rawBaseURL: String, model: String) throws -> URL {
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

        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModel = trimmedModel.isEmpty ? "gpt-realtime-2.1-mini" : trimmedModel
        components.queryItems = [URLQueryItem(name: "model", value: resolvedModel)]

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
        let realtimeSession = RealtimeTranscriptionSession(webSocketTask: task, settings: settings)
        try await realtimeSession.start()
        return realtimeSession
    }
}

// MARK: - Realtime Event Parser & Accumulator (Testable Pure State)

/// Pure state machine that parses OpenAI Realtime (GA & Beta) JSON events,
/// tracks uncommitted PCM byte count, joins multi-segment transcripts, and
/// produces `RealtimeTranscriptEvent` outputs + protocol actions.
struct RealtimeTranscriptAccumulator: Sendable {
    enum Action: Equatable, Sendable {
        case emit(RealtimeTranscriptEvent)
        case retryWithLegacySchema
        case resolveFinalize
        case failFinalize(String)
    }

    private(set) var committedSegments: [String] = []
    private(set) var currentSegment: String = ""
    private(set) var uncommittedBytes: Int = 0
    private(set) var hasActiveResponse: Bool = false
    private(set) var isFinalizing: Bool = false
    private(set) var useLegacySchema: Bool = false
    private(set) var didRetryLegacySchema: Bool = false

    mutating func recordAppendedAudio(byteCount: Int) {
        guard byteCount > 0 else { return }
        uncommittedBytes += byteCount
    }

    mutating func beginFinalizing() -> (shouldCommit: Bool, shouldWaitForResponse: Bool, useLegacySchema: Bool) {
        isFinalizing = true
        let hasTextAlready = !fullJoinedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shouldCommit = uncommittedBytes >= 9_600 || (!hasTextAlready && uncommittedBytes >= 4_800)
        let shouldWaitForResponse = shouldCommit || hasActiveResponse
        return (shouldCommit, shouldWaitForResponse, useLegacySchema)
    }

    var fullJoinedText: String {
        Self.join(committedSegments: committedSegments, currentSegment: currentSegment)
    }

    mutating func processEventData(_ data: Data) -> [Action] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            return []
        }

        switch type {
        case "session.created", "session.updated":
            return [.emit(.connected)]

        case "input_audio_buffer.committed":
            uncommittedBytes = 0
            return []

        case "response.created":
            hasActiveResponse = true
            return []

        case "response.output_text.delta",
             "response.text.delta",
             "conversation.item.input_audio_transcription.delta":
            if type == "response.output_text.delta" || type == "response.text.delta" {
                hasActiveResponse = true
            }
            guard let delta = object["delta"] as? String, !delta.isEmpty else {
                return []
            }
            currentSegment += delta
            return [
                .emit(.delta(delta)),
                .emit(.partialReplace(fullJoinedText))
            ]

        case "response.output_text.done",
             "response.text.done":
            hasActiveResponse = false
            let authoritativeText = (object["text"] as? String)
            return finalizeCurrentSegment(authoritativeText: authoritativeText)

        case "conversation.item.input_audio_transcription.completed":
            let authoritativeText = (object["transcript"] as? String)
            return finalizeCurrentSegment(authoritativeText: authoritativeText)

        case "response.done":
            hasActiveResponse = false
            if !currentSegment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                committedSegments.append(currentSegment)
                currentSegment = ""
            }
            var actions: [Action] = []
            if !fullJoinedText.isEmpty {
                actions.append(.emit(.partialReplace(fullJoinedText)))
            }
            if isFinalizing {
                actions.append(.resolveFinalize)
            }
            return actions

        case "error":
            return handleServerError(object)

        default:
            return []
        }
    }

    private mutating func finalizeCurrentSegment(authoritativeText: String?) -> [Action] {
        let chosen: String
        if let authoritativeText, !authoritativeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chosen = authoritativeText
        } else {
            chosen = currentSegment
        }
        currentSegment = ""

        let trimmedChosen = chosen.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedChosen.isEmpty {
            if isFinalizing,
               committedSegments.last?.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedChosen {
                return [.emit(.partialReplace(fullJoinedText))]
            }
            committedSegments.append(chosen)
        }
        return [.emit(.partialReplace(fullJoinedText))]
    }

    private mutating func handleServerError(_ object: [String: Any]) -> [Action] {
        let errorDict = object["error"] as? [String: Any]
        let code = (errorDict?["code"] as? String) ?? ""
        let param = (errorDict?["param"] as? String) ?? ""
        let message = ((errorDict?["message"] as? String) ?? "Realtime 服务返回未知错误")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Benign commit-empty race during finalize when VAD already committed the buffer.
        if isFinalizing && (code == "input_audio_buffer_commit_empty" || message.localizedCaseInsensitiveContains("buffer too small")) {
            if !hasActiveResponse && currentSegment.isEmpty {
                return [.resolveFinalize]
            }
            return []
        }

        // Benign active-response overlap during finalize.
        if isFinalizing && code == "conversation_already_has_active_response" {
            hasActiveResponse = true
            return []
        }

        // Initial GA session.update schema rejection -> fall back to legacy/beta schema.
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

        let gaFields = ["session.type", "output_modalities", "audio.input", "session.audio"]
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
    private let state = RealtimeSessionState()

    init(webSocketTask: URLSessionWebSocketTask, settings: AppSettings) {
        self.webSocketTask = webSocketTask
        self.settings = settings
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
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VoiceInputError.realtimeConnectionFailed(error.localizedDescription)
        }
    }

    func commitAndFinish() async throws -> String {
        let plan = await state.beginFinalizing()

        if plan.shouldCommit {
            do {
                let commitPayload = try Self.buildJSONString(["type": "input_audio_buffer.commit"])
                try await webSocketTask.send(.string(commitPayload))

                let responseCreatePayload = try Self.buildResponseCreateJSON(legacySchema: plan.useLegacySchema)
                try await webSocketTask.send(.string(responseCreatePayload))
            } catch is CancellationError {
                await cleanupTransport()
                throw CancellationError()
            } catch {
                await cleanupTransport()
                throw VoiceInputError.realtimeConnectionFailed(error.localizedDescription)
            }
        }

        var finalizeErrorMessage: String?
        if plan.shouldWaitForResponse {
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

    static func buildDictationInstructions(settings: AppSettings) -> String {
        var lines: [String] = [
            "You are a strict verbatim speech-to-text transcription engine.",
            "Transcribe the user's audio accurately with natural punctuation, preserving the original wording and mixed-language technical terms.",
            "NEVER answer questions, NEVER add commentary, and NEVER reply conversationally. Output ONLY the transcribed text."
        ]

        switch settings.language {
        case .auto:
            lines.append("Detect the spoken language automatically (including mixed Chinese/English).")
        case .zh:
            lines.append("Primary spoken language: Simplified Chinese (zh). Use natural Chinese punctuation.")
        case .en:
            lines.append("Primary spoken language: English (en). Use natural English capitalization and punctuation.")
        case .ja:
            lines.append("Primary spoken language: Japanese (ja). Use natural Japanese punctuation.")
        }

        if let sttPrompt = settings.effectiveSTTPrompt {
            lines.append("Vocabulary and context hints:\n\(sttPrompt)")
        }

        return lines.joined(separator: "\n")
    }

    static func buildSessionUpdateJSON(settings: AppSettings, legacySchema: Bool) throws -> String {
        let instructions = buildDictationInstructions(settings: settings)
        let sessionDict: [String: Any]

        if legacySchema {
            sessionDict = [
                "modalities": ["text"],
                "input_audio_format": "pcm16",
                "instructions": instructions,
                "turn_detection": [
                    "type": "server_vad",
                    "silence_duration_ms": 450,
                    "create_response": true
                ]
            ]
        } else {
            sessionDict = [
                "type": "realtime",
                "output_modalities": ["text"],
                "instructions": instructions,
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": 24_000
                        ],
                        "turn_detection": [
                            "type": "server_vad",
                            "threshold": 0.5,
                            "prefix_padding_ms": 300,
                            "silence_duration_ms": 450,
                            "create_response": true,
                            "interrupt_response": false
                        ]
                    ]
                ]
            ]
        }

        return try buildJSONString([
            "type": "session.update",
            "session": sessionDict
        ])
    }

    static func buildAudioAppendJSON(pcm16Data: Data) throws -> String {
        try buildJSONString([
            "type": "input_audio_buffer.append",
            "audio": pcm16Data.base64EncodedString()
        ])
    }

    static func buildResponseCreateJSON(legacySchema: Bool) throws -> String {
        let trailingInstructions = "Transcribe only newly spoken audio in the latest buffer. If there is only silence or background noise, output an empty string. Never repeat previous transcriptions."
        let responseConfig: [String: Any] = legacySchema
            ? ["modalities": ["text"], "instructions": trailingInstructions]
            : ["output_modalities": ["text"], "instructions": trailingInstructions]
        return try buildJSONString([
            "type": "response.create",
            "response": responseConfig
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

// MARK: - Internal Thread-Safe Actor

private actor RealtimeSessionState {
    enum TransportFailureOutcome {
        case ignore
        case emitError(String)
    }

    private var accumulator = RealtimeTranscriptAccumulator()
    private var receiveTask: Task<Void, Never>?
    private var finalizeWaiter: CheckedContinuation<Void, Error>?
    private var isClosed = false
    private var pendingFinalizeResult: Result<Void, Error>?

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

    func beginFinalizing() -> (shouldCommit: Bool, shouldWaitForResponse: Bool, useLegacySchema: Bool) {
        accumulator.beginFinalizing()
    }

    func processEventData(_ data: Data) -> [RealtimeTranscriptAccumulator.Action] {
        accumulator.processEventData(data)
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

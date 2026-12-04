import Foundation

/// HTTP client for `voice-gateway` health probing (`GET /healthz`, `GET /v1/models`)
/// and batch speech-to-text transcription (`POST /v1/audio/transcriptions`).
final class VoiceGatewayClient: VoiceGatewayClientProtocol, Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - URL Normalization

    /// Normalizes a user-configured gateway base URL (stripping trailing slashes and optional `/v1` suffix).
    static func normalizedBaseURL(from raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty
        else {
            throw VoiceInputError.invalidGatewayURL(raw)
        }

        components.query = nil
        components.fragment = nil

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/v1" {
            path = ""
        } else if path.hasSuffix("/v1") {
            path.removeLast(3)
        }
        components.path = path

        guard let normalized = components.url else {
            throw VoiceInputError.invalidGatewayURL(raw)
        }
        return normalized
    }

    static func endpointURL(baseURL raw: String, path: String) throws -> URL {
        let base = try normalizedBaseURL(from: raw)
        let cleanedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return base.appendingPathComponent(cleanedPath, isDirectory: false)
    }

    // MARK: - Public API

    func testConnection(baseURL: String, apiKey: String?) async -> GatewayHealthResult {
        let startedAt = ContinuousClock.now
        let healthURL: URL
        let modelsURL: URL
        do {
            healthURL = try Self.endpointURL(baseURL: baseURL, path: "healthz")
            modelsURL = try Self.endpointURL(baseURL: baseURL, path: "v1/models")
        } catch {
            return GatewayHealthResult(
                reachable: false,
                statusCode: nil,
                detail: error.localizedDescription,
                latencyMs: 0
            )
        }

        var healthRequest = URLRequest(url: healthURL)
        healthRequest.httpMethod = "GET"
        healthRequest.timeoutInterval = 5

        let healthResponse: HTTPURLResponse
        let healthData: Data
        do {
            let (data, response) = try await session.data(for: healthRequest)
            guard let http = response as? HTTPURLResponse else {
                return GatewayHealthResult(
                    reachable: false,
                    statusCode: nil,
                    detail: "未收到有效的 HTTP 响应。",
                    latencyMs: Self.elapsedMilliseconds(since: startedAt)
                )
            }
            healthResponse = http
            healthData = data
        } catch {
            return GatewayHealthResult(
                reachable: false,
                statusCode: nil,
                detail: error.localizedDescription,
                latencyMs: Self.elapsedMilliseconds(since: startedAt)
            )
        }

        let healthLatencyMs = Self.elapsedMilliseconds(since: startedAt)

        guard (200...299).contains(healthResponse.statusCode) else {
            let bodyMessage = Self.extractErrorMessage(from: healthData)
            let detail = bodyMessage.isEmpty
                ? "健康检查失败（HTTP \(healthResponse.statusCode)）"
                : "健康检查失败（HTTP \(healthResponse.statusCode)）：\(bodyMessage)"
            return GatewayHealthResult(
                reachable: false,
                statusCode: healthResponse.statusCode,
                detail: detail,
                latencyMs: healthLatencyMs
            )
        }

        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedKey.isEmpty else {
            return GatewayHealthResult(
                reachable: true,
                statusCode: healthResponse.statusCode,
                detail: "服务连接正常",
                latencyMs: healthLatencyMs
            )
        }

        var modelsRequest = URLRequest(url: modelsURL)
        modelsRequest.httpMethod = "GET"
        modelsRequest.timeoutInterval = 5
        modelsRequest.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")

        do {
            let (modelsData, modelsResponse) = try await session.data(for: modelsRequest)
            let totalLatencyMs = Self.elapsedMilliseconds(since: startedAt)
            guard let httpModels = modelsResponse as? HTTPURLResponse else {
                return GatewayHealthResult(
                    reachable: false,
                    statusCode: nil,
                    detail: "模型接口未返回有效 HTTP 响应。",
                    latencyMs: totalLatencyMs
                )
            }

            if (200...299).contains(httpModels.statusCode) {
                return GatewayHealthResult(
                    reachable: true,
                    statusCode: httpModels.statusCode,
                    detail: "连接正常（API Key 验证通过）",
                    latencyMs: totalLatencyMs
                )
            }

            let errMsg = Self.extractErrorMessage(from: modelsData)
            if httpModels.statusCode == 401 || httpModels.statusCode == 403 {
                let detail = errMsg.isEmpty
                    ? "服务可达，但 API Key 无效（HTTP \(httpModels.statusCode)）"
                    : "服务可达，但认证失败（HTTP \(httpModels.statusCode)）：\(errMsg)"
                return GatewayHealthResult(
                    reachable: false,
                    statusCode: httpModels.statusCode,
                    detail: detail,
                    latencyMs: totalLatencyMs
                )
            }

            let detail = errMsg.isEmpty
                ? "服务可达，但鉴权探测返回 HTTP \(httpModels.statusCode)"
                : "服务可达，但鉴权探测返回 HTTP \(httpModels.statusCode)：\(errMsg)"
            return GatewayHealthResult(
                reachable: false,
                statusCode: httpModels.statusCode,
                detail: detail,
                latencyMs: totalLatencyMs
            )
        } catch {
            return GatewayHealthResult(
                reachable: false,
                statusCode: nil,
                detail: "健康检查通过，但验证 API Key 失败：\(error.localizedDescription)",
                latencyMs: Self.elapsedMilliseconds(since: startedAt)
            )
        }
    }

    func transcribe(wavData: Data, settings: AppSettings, apiKey: String?) async throws -> STTResult {
        guard !wavData.isEmpty else {
            throw VoiceInputError.emptyAudioData
        }

        let startedAt = ContinuousClock.now
        let url = try Self.endpointURL(baseURL: settings.gatewayBaseURL, path: "v1/audio/transcriptions")
        let boundary = "VoiceInput-\(UUID().uuidString)"

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }

        request.httpBody = Self.buildMultipartBody(
            boundary: boundary,
            wavData: wavData,
            model: settings.sttModel,
            language: settings.language.sttParameter,
            prompt: settings.effectiveSTTPrompt
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VoiceInputError.networkFailure(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw VoiceInputError.invalidResponse("非 HTTP 响应")
        }

        let latencyMs = Self.elapsedMilliseconds(since: startedAt)

        switch httpResponse.statusCode {
        case 200...299:
            let decoded: TranscriptionResponsePayload
            do {
                decoded = try JSONDecoder().decode(TranscriptionResponsePayload.self, from: data)
            } catch {
                throw VoiceInputError.invalidResponse(error.localizedDescription)
            }

            let trimmedText = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedText.isEmpty else {
                throw VoiceInputError.emptyTranscript
            }

            let provider = httpResponse
                .value(forHTTPHeaderField: "x-voice-provider")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedProvider = (provider?.isEmpty == false) ? provider : nil

            return STTResult(
                text: trimmedText,
                provider: normalizedProvider,
                latencyMs: latencyMs
            )

        case 401:
            throw VoiceInputError.unauthorized(Self.extractErrorMessage(from: data))

        case 413:
            throw VoiceInputError.payloadTooLarge(maxMB: 26)

        case 429:
            throw VoiceInputError.gatewayRateLimited(Self.extractErrorMessage(from: data))

        default:
            throw VoiceInputError.gatewayServerError(
                statusCode: httpResponse.statusCode,
                message: Self.extractErrorMessage(from: data)
            )
        }
    }

    // MARK: - Multipart & Parsing Helpers

    static func buildMultipartBody(
        boundary: String,
        wavData: Data,
        model: String,
        language: String?,
        prompt: String?
    ) -> Data {
        var body = Data()

        func appendString(_ string: String) {
            body.append(Data(string.utf8))
        }

        func appendField(name: String, value: String) {
            appendString("--\(boundary)\r\n")
            appendString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            appendString("\(value)\r\n")
        }

        appendString("--\(boundary)\r\n")
        appendString("Content-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\n")
        appendString("Content-Type: audio/wav\r\n\r\n")
        body.append(wavData)
        appendString("\r\n")

        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            appendField(name: "model", value: trimmedModel)
        }

        if let language {
            let trimmedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedLanguage.isEmpty {
                appendField(name: "language", value: trimmedLanguage)
            }
        }

        if let prompt {
            let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPrompt.isEmpty {
                appendField(name: "prompt", value: trimmedPrompt)
            }
        }

        appendString("--\(boundary)--\r\n")
        return body
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let envelope = try? JSONDecoder().decode(GatewayErrorEnvelope.self, from: data) {
            let trimmed = envelope.error.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return String(raw.prefix(240))
        }
        return ""
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let components = duration.components
        let ms = Int64(components.seconds) * 1000 + components.attoseconds / 1_000_000_000_000_000
        return max(0, Int(ms))
    }
}

private struct TranscriptionResponsePayload: Decodable {
    let text: String
}

private struct GatewayErrorEnvelope: Decodable {
    struct Detail: Decodable {
        let message: String
    }

    let error: Detail
}

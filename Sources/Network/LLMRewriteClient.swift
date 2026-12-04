import Foundation

/// Client for optional external OpenAI-compatible `/v1/chat/completions` text cleanup.
final class LLMRewriteClient: LLMRewriteClientProtocol, Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - URL & Prompt Helpers

    /// Normalizes a configured LLM base URL (with or without `/v1` or `/chat/completions`)
    /// to the full `.../chat/completions` endpoint URL.
    static func chatCompletionsURL(from rawBaseURL: String) throws -> URL {
        let trimmed = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty
        else {
            throw VoiceInputError.llmRewriteFailed("无效的 LLM 服务地址：\(rawBaseURL)")
        }

        components.query = nil
        components.fragment = nil

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }

        if path.hasSuffix("/chat/completions") {
            // Already points to chat/completions
        } else if path.hasSuffix("/v1") {
            path += "/chat/completions"
        } else {
            path += "/v1/chat/completions"
        }

        components.path = path
        guard let url = components.url else {
            throw VoiceInputError.llmRewriteFailed("无效的 LLM 服务地址：\(rawBaseURL)")
        }
        return url
    }

    static func buildSystemPrompt(settings: AppSettings) -> String {
        var prompt = settings.effectiveLLMSystemPrompt
        let cleanedTerms = settings.customVocabulary
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanedTerms.isEmpty {
            prompt += "\n\n常用词汇与专有名词（请优先保留准确拼写）：\(cleanedTerms.joined(separator: ", "))"
        }
        return prompt
    }

    // MARK: - Public API

    func rewrite(text: String, settings: AppSettings, apiKey: String?) async throws -> String {
        let trimmedInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else {
            throw VoiceInputError.emptyTranscript
        }

        let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw VoiceInputError.llmRewriteFailed("未配置 LLM 模型名称。")
        }

        let endpoint = try Self.chatCompletionsURL(from: settings.llmBaseURL)
        let payload = ChatCompletionRequest(
            model: model,
            temperature: 0.1,
            messages: [
                ChatMessage(role: "system", content: Self.buildSystemPrompt(settings: settings)),
                ChatMessage(role: "user", content: trimmedInput)
            ]
        )

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }

        do {
            request.httpBody = try JSONEncoder().encode(payload)
        } catch {
            throw VoiceInputError.llmRewriteFailed(error.localizedDescription)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VoiceInputError.llmRewriteFailed(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw VoiceInputError.llmRewriteFailed("未收到有效的 HTTP 响应。")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let serverMessage = Self.extractErrorMessage(from: data)
            let detail = serverMessage.isEmpty
                ? "HTTP \(httpResponse.statusCode)"
                : "HTTP \(httpResponse.statusCode)：\(serverMessage)"
            throw VoiceInputError.llmRewriteFailed(detail)
        }

        let decoded: ChatCompletionResponse
        do {
            decoded = try JSONDecoder().decode(ChatCompletionResponse.self, from: data)
        } catch {
            throw VoiceInputError.llmRewriteFailed("响应解析失败：\(error.localizedDescription)")
        }

        let content = decoded.choices.first?.message.content?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !content.isEmpty else {
            throw VoiceInputError.llmRewriteFailed("服务端返回的润色结果为空。")
        }
        return content
    }

    func testConnection(settings: AppSettings, apiKey: String?) async throws -> String {
        try await rewrite(
            text: "嗯那个今天测试一下语音输入系统",
            settings: settings,
            apiKey: apiKey
        )
    }

    // MARK: - Helpers

    private static func extractErrorMessage(from data: Data) -> String {
        if let envelope = try? JSONDecoder().decode(LLMErrorEnvelope.self, from: data) {
            let msg = envelope.error.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !msg.isEmpty {
                return msg
            }
        }
        if let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return String(raw.prefix(240))
        }
        return ""
    }
}

private struct ChatCompletionRequest: Encodable {
    let model: String
    let temperature: Double
    let messages: [ChatMessage]
}

private struct ChatMessage: Codable {
    let role: String
    let content: String
}

private struct ChatCompletionResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let content: String?
        }

        let message: Message
    }

    let choices: [Choice]
}

private struct LLMErrorEnvelope: Decodable {
    struct Detail: Decodable {
        let message: String
    }

    let error: Detail
}

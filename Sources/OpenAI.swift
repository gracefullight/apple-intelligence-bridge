import Foundation
import FoundationModels

struct APIError: Error, Sendable {
    var status: Int
    var type: String
    var code: String
    var message: String
}

/// The model's window holds the prompt and the answer. `tokenBudget` is what
/// the bridge cuts a prompt down to, 0 when it sends prompts as they came.
private func contextWindowExceeded(_ window: String, tokenBudget: Int) -> APIError {
    let message = tokenBudget > 0
        ? "Prompt and answer together exceed Apple Intelligence's \(window); the prompt may take up to \(tokenBudget) tokens of it. Ask for a shorter answer, or start the bridge with a lower --max-context-tokens <n>."
        : "Prompt exceeds Apple Intelligence's \(window). Shorten the conversation, or let the bridge cut long requests down to fit: --max-context-tokens <n> (macOS 26.4 or later)."
    return APIError(status: 400, type: "invalid_request_error", code: "context_length_exceeded", message: message)
}

func mapError(_ error: any Error, tokenBudget: Int = 0) -> APIError {
    if let api = error as? APIError { return api }

    if #available(macOS 27.0, *), let e = error as? LanguageModelError {
        switch e {
        case .contextSizeExceeded(let ctx):
            return contextWindowExceeded("\(ctx.contextSize)-token context window (\(ctx.tokenCount) tokens needed)", tokenBudget: tokenBudget)
        case .rateLimited:
            return APIError(status: 429, type: "rate_limit_error", code: "rate_limited", message: "Apple Intelligence rate limit reached. Retry later.")
        case .guardrailViolation:
            return APIError(status: 400, type: "invalid_request_error", code: "guardrail_violation", message: "Request blocked by Apple Intelligence safety guardrails.")
        case .refusal:
            return APIError(status: 400, type: "invalid_request_error", code: "model_refusal", message: "The model refused to answer this request.")
        case .unsupportedLanguageOrLocale:
            return APIError(status: 400, type: "invalid_request_error", code: "unsupported_language", message: "The prompt language is not supported by Apple Intelligence. See --status for supported languages.")
        case .timeout:
            return APIError(status: 503, type: "server_error", code: "generation_timeout", message: "Apple Intelligence generation timed out.")
        case .unsupportedCapability, .unsupportedTranscriptContent, .unsupportedGenerationGuide:
            return APIError(status: 422, type: "invalid_request_error", code: "unsupported_content", message: "Unsupported request content: \(e.localizedDescription)")
        @unknown default:
            return APIError(status: 500, type: "server_error", code: "model_error", message: e.localizedDescription)
        }
    }

    if let e = error as? LanguageModelSession.GenerationError {
        switch e {
        case .exceededContextWindowSize:
            return contextWindowExceeded("~4096-token context window", tokenBudget: tokenBudget)
        case .guardrailViolation:
            return APIError(status: 400, type: "invalid_request_error", code: "guardrail_violation", message: "Request blocked by Apple Intelligence safety guardrails.")
        case .unsupportedLanguageOrLocale:
            return APIError(status: 400, type: "invalid_request_error", code: "unsupported_language", message: "The prompt language is not supported by Apple Intelligence. See --status for supported languages.")
        case .rateLimited:
            return APIError(status: 429, type: "rate_limit_error", code: "rate_limited", message: "Apple Intelligence rate limit reached. Retry later.")
        case .assetsUnavailable:
            return APIError(status: 503, type: "server_error", code: "model_not_ready", message: "Apple Intelligence model assets are not ready yet.")
        case .concurrentRequests:
            return APIError(status: 429, type: "rate_limit_error", code: "concurrent_requests", message: "Another generation is already running. Requests are serialized; retry shortly.")
        case .refusal:
            return APIError(status: 400, type: "invalid_request_error", code: "model_refusal", message: "The model refused to answer this request.")
        case .decodingFailure, .unsupportedGuide:
            return APIError(status: 422, type: "invalid_request_error", code: "generation_failure", message: e.localizedDescription)
        @unknown default:
            return APIError(status: 500, type: "server_error", code: "generation_error", message: e.localizedDescription)
        }
    }

    if #available(macOS 27.0, *), let e = error as? LanguageModelSession.Error {
        switch e {
        case .concurrentRequests:
            return APIError(status: 429, type: "rate_limit_error", code: "concurrent_requests", message: "Another generation is already running. Retry shortly.")
        case .transcriptMutationWhileResponding:
            return APIError(status: 500, type: "server_error", code: "session_error", message: e.localizedDescription)
        @unknown default:
            return APIError(status: 500, type: "server_error", code: "session_error", message: e.localizedDescription)
        }
    }

    return APIError(status: 500, type: "server_error", code: "internal_error", message: String(describing: error))
}

struct ChatRequest {
    var model: String
    var stream: Bool
    var instructions: String?
    var prompt: String
    var temperature: Double?
    var maxTokens: Int?
    /// Set when --max-context-tokens had to leave part of the request out.
    var selection: SelectionReport?
}

func messageParts(_ content: Any?) -> [String] {
    if let s = content as? String { return [s] }
    if let parts = content as? [[String: Any]] {
        return parts.compactMap { part -> String? in
            guard let type = part["type"] as? String else { return nil }
            guard type == "text" || type == "input_text" else { return nil }
            return part["text"] as? String
        }
    }
    return []
}

func parseChatRequest(_ body: Data, config: BridgeConfig) async throws -> ChatRequest {
    let obj: Any
    do {
        obj = try JSONSerialization.jsonObject(with: body)
    } catch {
        throw APIError(status: 400, type: "invalid_request_error", code: "invalid_json", message: "Request body is not valid JSON.")
    }
    guard let dict = obj as? [String: Any] else {
        throw APIError(status: 400, type: "invalid_request_error", code: "invalid_request", message: "Request body must be a JSON object.")
    }
    let model = dict["model"] as? String ?? canonicalModelID
    guard modelAliases.contains(model) else {
        throw APIError(status: 404, type: "invalid_request_error", code: "model_not_found", message: "Unknown model '\(model)'. Use 'apple-intelligence'.")
    }
    guard let messages = dict["messages"] as? [[String: Any]], !messages.isEmpty else {
        throw APIError(status: 400, type: "invalid_request_error", code: "missing_messages", message: "'messages' must be a non-empty array.")
    }
    let stream = dict["stream"] as? Bool ?? false
    let temperature = dict["temperature"] as? Double
    let maxTokens = dict["max_tokens"] as? Int ?? dict["max_completion_tokens"] as? Int
    if dict["tools"] != nil {
        logNotice("request carries 'tools'; Apple Intelligence tool calling is not bridged, ignoring")
    }
    let conversation = try readConversation(messages)
    if #available(macOS 26.4, *), config.maxContextTokens > 0 {
        let fitted = try await selectContext(conversation, budget: config.maxContextTokens)
        return ChatRequest(model: model, stream: stream, instructions: fitted.instructions, prompt: fitted.prompt, temperature: temperature, maxTokens: maxTokens, selection: fitted.report)
    }
    let (instructions, prompt) = try buildPrompt(conversation, config: config)
    return ChatRequest(model: model, stream: stream, instructions: instructions, prompt: prompt, temperature: temperature, maxTokens: maxTokens)
}

/// A chat request's messages, sorted into session instructions and turns.
struct Conversation {
    var systemParts: [String]
    var turns: [(role: String, text: String)]
    /// Text parts of the last turn; its text is these joined by newlines.
    var finalParts: [String]
}

func readConversation(_ messages: [[String: Any]]) throws -> Conversation {
    var systemParts: [String] = []
    var turns: [(role: String, text: String)] = []
    var finalParts: [String] = []
    for message in messages {
        let role = message["role"] as? String ?? "user"
        let parts = messageParts(message["content"])
        let text = parts.joined(separator: "\n")
        if text.isEmpty { continue }
        if role == "system" || role == "developer" {
            systemParts.append(text)
        } else {
            turns.append((role, text))
            finalParts = parts
        }
    }
    guard !turns.isEmpty else {
        throw APIError(status: 400, type: "invalid_request_error", code: "missing_user_message", message: "No user/assistant message with text content found.")
    }
    return Conversation(systemParts: systemParts, turns: turns, finalParts: finalParts)
}

/// A chat request's instructions and conversation while they are being cut
/// down to what the model can take.
private struct PromptDraft {
    var system: String?
    var turns: [(role: String, text: String)]
    /// Text parts of the last turn; its text is these joined by newlines.
    var finalParts: [String]

    var prompt: String {
        if turns.count == 1 && turns[0].role == "user" { return turns[0].text }
        let lines = turns.map { turn -> String in
            let label = turn.role == "assistant" ? "Assistant" : "User"
            return "\(label): \(turn.text)"
        }
        return lines.joined(separator: "\n\n") + "\n\nReply to the last user message as the assistant."
    }

    var size: Int { (system?.count ?? 0) + prompt.count }

    mutating func compactSystem() {
        guard let full = system, full.count > 1024 else { return }
        system = String(full.prefix(1024)) + "\n[system prompt truncated by --compact-system]"
        logNotice("--compact-system: system instructions truncated from \(full.count) to 1024 chars")
    }

    /// Sheds content, least valuable first, until the draft fits `budget`:
    /// oldest turns, then leading parts of the last turn, then system text.
    mutating func fit(into budget: Int) throws {
        dropOldestTurns(toFit: budget)
        dropLeadingPartsOfLastTurn(toFit: budget)
        trimSystem(toFit: budget)
        guard size <= budget else {
            throw APIError(
                status: 400, type: "invalid_request_error", code: "context_length_exceeded",
                message: "Final user message alone exceeds the configured --max-context-chars budget (\(budget))."
            )
        }
    }

    private mutating func dropOldestTurns(toFit budget: Int) {
        while size > budget && turns.count > 1 {
            let dropped = turns.removeFirst()
            logNotice("--max-context-chars: dropped oldest \(dropped.role) message (\(dropped.text.count) chars) to fit \(budget)-char budget")
        }
    }

    /// Agent clients pack injected context and the actual request into one
    /// multi-part message, request last. Only a last turn that could not fit
    /// even without system text gives up its leading parts.
    private mutating func dropLeadingPartsOfLastTurn(toFit budget: Int) {
        guard prompt.count > budget else { return }
        while size > budget && finalParts.count > 1 {
            let dropped = finalParts.removeFirst()
            turns[turns.count - 1].text = finalParts.joined(separator: "\n")
            logNotice("--max-context-chars: dropped leading part of final message (\(dropped.count) chars) to fit \(budget)-char budget")
        }
    }

    private mutating func trimSystem(toFit budget: Int) {
        guard size > budget, let full = system else { return }
        let keep = max(0, budget - prompt.count - 64)
        guard keep < full.count else { return }
        system = keep > 0 ? String(full.prefix(keep)) + "\n[system prompt truncated by --max-context-chars]" : nil
        logNotice("--max-context-chars: system instructions trimmed to \(keep) chars to fit \(budget)-char budget")
    }
}

func buildPrompt(_ conversation: Conversation, config: BridgeConfig) throws -> (instructions: String?, prompt: String) {
    var draft = PromptDraft(
        system: conversation.systemParts.isEmpty ? nil : conversation.systemParts.joined(separator: "\n\n"),
        turns: conversation.turns,
        finalParts: conversation.finalParts
    )
    if config.compactSystem { draft.compactSystem() }
    if config.maxContextChars > 0 { try draft.fit(into: config.maxContextChars) }
    return (draft.system, draft.prompt)
}

func errorJSON(_ error: APIError) -> [String: Any] {
    ["error": ["message": error.message, "type": error.type, "code": error.code, "param": NSNull()]]
}

func usageJSON(_ usage: UsageInfo?) -> [String: Any] {
    let prompt = usage?.promptTokens ?? 0
    let completion = usage?.completionTokens ?? 0
    return ["prompt_tokens": prompt, "completion_tokens": completion, "total_tokens": prompt + completion]
}

func completionJSON(id: String, created: Int, model: String, content: String, usage: UsageInfo?) -> [String: Any] {
    [
        "id": id,
        "object": "chat.completion",
        "created": created,
        "model": model,
        "choices": [[
            "index": 0,
            "message": ["role": "assistant", "content": content],
            "finish_reason": "stop",
        ]],
        "usage": usageJSON(usage),
    ]
}

func chunkJSON(id: String, created: Int, model: String, delta: [String: Any], finishReason: String?, usage: UsageInfo? = nil) -> [String: Any] {
    var choice: [String: Any] = ["index": 0, "delta": delta]
    choice["finish_reason"] = finishReason ?? NSNull()
    var obj: [String: Any] = [
        "id": id,
        "object": "chat.completion.chunk",
        "created": created,
        "model": model,
        "choices": [choice],
    ]
    if let usage { obj["usage"] = usageJSON(usage) }
    return obj
}

func modelsJSON() -> [String: Any] {
    [
        "object": "list",
        "data": [[
            "id": canonicalModelID,
            "object": "model",
            "created": Int(Date().timeIntervalSince1970),
            "owned_by": "apple",
        ]],
    ]
}
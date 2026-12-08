import Foundation
import FoundationModels

struct APIError: Error, Sendable {
    var status: Int
    var type: String
    var code: String
    var message: String
}

func mapError(_ error: any Error) -> APIError {
    if let api = error as? APIError { return api }

    if #available(macOS 27.0, *), let e = error as? LanguageModelError {
        switch e {
        case .contextSizeExceeded(let ctx):
            return APIError(
                status: 400, type: "invalid_request_error", code: "context_length_exceeded",
                message: "Prompt exceeds Apple Intelligence's context window (\(ctx.tokenCount) tokens > \(ctx.contextSize) token limit). Shorten the conversation, or start the bridge with --compact-system / --max-context-chars <n>."
            )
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
            return APIError(
                status: 400, type: "invalid_request_error", code: "context_length_exceeded",
                message: "Prompt exceeds Apple Intelligence's ~4096-token context window. Shorten the conversation, or start the bridge with --compact-system / --max-context-chars <n>."
            )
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

func messageText(_ content: Any?) -> String {
    messageParts(content).joined(separator: "\n")
}

func parseChatRequest(_ body: Data, config: BridgeConfig) throws -> ChatRequest {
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
    let (instructions, prompt) = try buildPrompt(messages: messages, config: config)
    return ChatRequest(model: model, stream: stream, instructions: instructions, prompt: prompt, temperature: temperature, maxTokens: maxTokens)
}

func buildPrompt(messages: [[String: Any]], config: BridgeConfig) throws -> (instructions: String?, prompt: String) {
    var systemParts: [String] = []
    var conversation: [(role: String, text: String)] = []
    var finalParts: [String] = []
    for message in messages {
        let role = message["role"] as? String ?? "user"
        let parts = messageParts(message["content"])
        let text = parts.joined(separator: "\n")
        if text.isEmpty { continue }
        if role == "system" || role == "developer" {
            systemParts.append(text)
        } else {
            conversation.append((role, text))
            finalParts = parts
        }
    }
    guard !conversation.isEmpty else {
        throw APIError(status: 400, type: "invalid_request_error", code: "missing_user_message", message: "No user/assistant message with text content found.")
    }

    var system = systemParts.isEmpty ? nil : systemParts.joined(separator: "\n\n")
    if config.compactSystem, let s = system, s.count > 1024 {
        system = String(s.prefix(1024)) + "\n[system prompt truncated by --compact-system]"
        logNotice("--compact-system: system instructions truncated from \(s.count) to 1024 chars")
    }

    func render(_ entries: [(role: String, text: String)]) -> String {
        if entries.count == 1 && entries[0].role == "user" { return entries[0].text }
        let lines = entries.map { entry -> String in
            let label = entry.role == "assistant" ? "Assistant" : "User"
            return "\(label): \(entry.text)"
        }
        return lines.joined(separator: "\n\n") + "\n\nReply to the last user message as the assistant."
    }

    var entries = conversation
    var prompt = render(entries)

    let budget = config.maxContextChars
    if budget > 0 {
        while (system?.count ?? 0) + prompt.count > budget && entries.count > 1 {
            let dropped = entries.removeFirst()
            prompt = render(entries)
            logNotice("--max-context-chars: dropped oldest \(dropped.role) message (\(dropped.text.count) chars) to fit \(budget)-char budget")
        }
        // Agent clients pack injected context and the actual request into one
        // multi-part message, request last. When that message alone is over
        // budget (previously always a 400), shed its leading parts instead.
        if prompt.count > budget {
            while (system?.count ?? 0) + prompt.count > budget && finalParts.count > 1 {
                let dropped = finalParts.removeFirst()
                entries[entries.count - 1].text = finalParts.joined(separator: "\n")
                prompt = render(entries)
                logNotice("--max-context-chars: dropped leading part of final message (\(dropped.count) chars) to fit \(budget)-char budget")
            }
        }
        if (system?.count ?? 0) + prompt.count > budget, let s = system {
            let keep = max(0, budget - prompt.count - 64)
            if keep < s.count {
                system = keep > 0 ? String(s.prefix(keep)) + "\n[system prompt truncated by --max-context-chars]" : nil
                logNotice("--max-context-chars: system instructions trimmed to \(keep) chars to fit \(budget)-char budget")
            }
        }
        if (system?.count ?? 0) + prompt.count > budget {
            throw APIError(
                status: 400, type: "invalid_request_error", code: "context_length_exceeded",
                message: "Final user message alone exceeds the configured --max-context-chars budget (\(budget))."
            )
        }
    }
    return (system, prompt)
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
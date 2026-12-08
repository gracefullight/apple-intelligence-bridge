import Foundation
import FoundationModels

struct UsageInfo: Sendable {
    var promptTokens: Int
    var completionTokens: Int
}

struct CompletionResult: Sendable {
    var content: String
    var usage: UsageInfo?
}

actor ModelRunner {
    private let config: BridgeConfig

    init(config: BridgeConfig) {
        self.config = config
    }

    private func ensureAvailable() throws {
        switch SystemLanguageModel.default.availability {
        case .available:
            return
        case .unavailable(let reason):
            throw APIError(
                status: 503,
                type: "server_error",
                code: "model_unavailable",
                message: "Apple Intelligence is unavailable (\(unavailableReasonText(reason))). Check System Settings > Apple Intelligence & Siri."
            )
        }
    }

    func complete(instructions: String?, prompt: String, temperature: Double?, maxTokens: Int?) async throws -> CompletionResult {
        try ensureAvailable()
        let session = LanguageModelSession(model: .default, instructions: instructions)
        let options = GenerationOptions(temperature: temperature, maximumResponseTokens: maxTokens)
        let response = try await session.respond(to: prompt, options: options)
        return CompletionResult(content: response.content, usage: usageInfo(response))
    }

    // onDelta returns false when the client disconnected; generation stops early.
    func stream(
        instructions: String?,
        prompt: String,
        temperature: Double?,
        maxTokens: Int?,
        onDelta: @Sendable (String) -> Bool
    ) async throws -> UsageInfo? {
        try ensureAvailable()
        let session = LanguageModelSession(model: .default, instructions: instructions)
        let options = GenerationOptions(temperature: temperature, maximumResponseTokens: maxTokens)
        let stream = session.streamResponse(to: prompt, options: options)
        var emitted = ""
        var usage: UsageInfo?
        for try await snapshot in stream {
            let full = snapshot.content
            // Snapshots are cumulative; emit only the new suffix.
            let delta: String
            if full.hasPrefix(emitted) {
                delta = String(full.dropFirst(emitted.count))
            } else {
                let old = Array(emitted)
                let new = Array(full)
                var common = 0
                while common < min(old.count, new.count) && old[common] == new[common] { common += 1 }
                delta = String(new[common...])
            }
            emitted = full
            if #available(macOS 27.0, *) {
                usage = UsageInfo(
                    promptTokens: snapshot.usage.input.totalTokenCount,
                    completionTokens: snapshot.usage.output.totalTokenCount
                )
            }
            if !delta.isEmpty && !onDelta(delta) {
                logNotice("client disconnected mid-stream; stopping generation")
                break
            }
        }
        return usage
    }

    private func usageInfo(_ response: LanguageModelSession.Response<String>) -> UsageInfo? {
        if #available(macOS 27.0, *) {
            return UsageInfo(
                promptTokens: response.usage.input.totalTokenCount,
                completionTokens: response.usage.output.totalTokenCount
            )
        }
        return nil
    }
}

func unavailableReasonText(_ reason: SystemLanguageModel.Availability.UnavailableReason) -> String {
    switch reason {
    case .deviceNotEligible: return "deviceNotEligible"
    case .appleIntelligenceNotEnabled: return "appleIntelligenceNotEnabled"
    case .modelNotReady: return "modelNotReady"
    @unknown default: return "unknown"
    }
}
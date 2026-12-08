import Foundation
import FoundationModels

private let completionsAPI = "openai-completions"

/// Aside refuses any model whose declared window is below what its own agent
/// prompt needs ("Context window too small for Aside (needs 25,122 tokens)"),
/// which rules out the real 4,096-token window. The entry therefore declares
/// this larger window and relies on the bridge's --compact-system and
/// --max-context-chars flags to cut each request down to what the model fits.
private let declaredContextWindow = 65_536

/// Provider ids Aside reserves for its built-in providers and local presets.
private let reservedProviderIDs: Set<String> = [
    "aside", "chatgpt", "claude-code", "anthropic", "openai", "openai-codex", "meta", "meta-muse",
    "xai-grok-oauth", "kimi-code", "openrouter", "opencode", "opencode-go", "qwen-token-plan",
    "vercel-ai-gateway", "vercel-token-pass", "cloudflare-ai-gateway", "deepseek", "commandcode",
    "minimax", "moonshotai", "kimi-coding", "zai", "google", "github-copilot", "xai", "xiaomi",
    "xiaomi-token-plan-cn", "xiaomi-token-plan-ams", "xiaomi-token-plan-sgp", "custom-json",
    "ollama", "lm-studio",
]

private func modelContextTokens() -> Int {
    let size = SystemLanguageModel.default.contextSize
    return size > 0 ? size : 4096
}

/// Aside: `providers.<provider>` in ~/.aside/u/<account>/models.json, the
/// pi-compatible custom provider file behind Settings > Models > Providers >
/// Connect > Add custom provider.
struct AsideIntegration: Integration {
    func configLocation(_ opts: RegistrationOptions) -> (directory: URL, fileName: String) {
        (FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aside/u/\(opts.asideAccount)"), "models.json")
    }

    func register(in root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
        guard !reservedProviderIDs.contains(opts.provider) else {
            throw RegistrationError("\"\(opts.provider)\" is a built-in Aside provider id; pick another id with --provider")
        }
        var providers = try childObject(root, "providers", in: file)
        var entry = JSONObject()
        if let existing = providers[opts.provider] {
            guard let object = existing.objectValue, isOwnProvider(object) else {
                throw RegistrationError("provider \"\(opts.provider)\" already exists in \(file) and is not a local bridge entry; pick another id with --provider")
            }
            entry = object
        }
        setIfMissing(&entry, "name", .text(BridgeEntry.providerName))
        setString(&entry, "baseUrl", opts.baseURL)
        setString(&entry, "api", completionsAPI)
        setIfMissing(&entry, "apiKey", .text(BridgeEntry.placeholderAPIKey))
        setIfMissing(&entry, "authHeader", .bool(true))
        var models: [JSONValue] = []
        if let value = entry["models"] {
            guard let list = value.arrayValue else {
                throw RegistrationError("\"providers.\(opts.provider).models\" in \(file) is not an array; refusing to overwrite it")
            }
            models = list
        }
        let index = models.firstIndex { $0.objectValue?["id"]?.stringValue == opts.model }
        var model = index.flatMap { models[$0].objectValue } ?? JSONObject()
        setString(&model, "id", opts.model)
        setIfMissing(&model, "name", .text(BridgeEntry.modelName))
        setIfMissing(&model, "reasoning", .bool(false))
        setIfMissing(&model, "input", .array([.text("text")]))
        setIfMissing(&model, "contextWindow", .int(declaredContextWindow))
        setIfMissing(&model, "maxTokens", .int(modelContextTokens() / 2))
        if let index {
            models[index] = .object(model)
        } else {
            models.append(.object(model))
        }
        entry["models"] = .array(models)
        providers[opts.provider] = .object(entry)
        root["providers"] = .object(providers)
        return EditNotes(summary: "\(opts.provider)/\(opts.model) -> \(opts.baseURL) (account u\(opts.asideAccount))")
    }

    func unregister(from root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
        let notes = EditNotes(summary: "\(opts.provider)/\(opts.model) (account u\(opts.asideAccount))")
        guard var providers = root["providers"]?.objectValue, let existing = providers[opts.provider] else { return notes }
        guard var entry = existing.objectValue, isOwnProvider(entry) else {
            throw RegistrationError("provider \"\(opts.provider)\" in \(file) is not a local bridge entry; leaving it untouched")
        }
        var models = entry["models"]?.arrayValue ?? []
        let before = models.count
        models.removeAll { $0.objectValue?["id"]?.stringValue == opts.model }
        guard models.count != before || models.isEmpty else { return notes }
        if models.isEmpty {
            providers[opts.provider] = nil
        } else {
            entry["models"] = .array(models)
            providers[opts.provider] = .object(entry)
        }
        root["providers"] = .object(providers)
        return notes
    }

    func registeredSummary(in root: JSONObject, _ opts: RegistrationOptions) -> String? {
        guard let entry = root["providers"]?.objectValue?[opts.provider]?.objectValue,
              isOwnProvider(entry),
              (entry["models"]?.arrayValue ?? []).contains(where: { $0.objectValue?["id"]?.stringValue == opts.model })
        else { return nil }
        return "\(opts.provider)/\(opts.model) -> \(entry["baseUrl"]?.stringValue ?? "?") (account u\(opts.asideAccount))"
    }

    func usageHints(_ opts: RegistrationOptions) -> [String] {
        [
            "start the bridge (\(opts.startCommand) --compact-system --max-context-chars 8000), then pick \(opts.provider)/\(opts.model) in Aside or: aside -m \(opts.provider)/\(opts.model) \"<prompt>\"",
            "both flags are needed: the entry declares a \(declaredContextWindow)-token window because Aside rejects smaller models, and the bridge trims each request to the real one",
            "text answers only: Aside's browser actions need tool calling, which the bridge does not provide",
            "same entry via the UI: Settings > Models > Providers > Connect > Add custom provider (paste the JSON from --dry-run)",
        ]
    }

    private func isOwnProvider(_ entry: JSONObject) -> Bool {
        isLoopbackURL(entry["baseUrl"]?.stringValue) && (entry["api"]?.stringValue ?? completionsAPI) == completionsAPI
    }
}

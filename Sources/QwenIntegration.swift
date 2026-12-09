import Foundation

private let apiKeyEnvName = "APPLE_INTELLIGENCE_API_KEY"

/// Qwen Code: an entry in `modelProviders.openai[]` of ~/.qwen/settings.json.
/// Qwen Code reads the API key from the env var the entry names, so a
/// placeholder value goes into the file's `env` block.
struct QwenIntegration: Integration {
    func configLocation(_ opts: RegistrationOptions) -> (directory: URL, fileName: String) {
        (FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qwen"), "settings.json")
    }

    func register(in root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
        var (providers, list) = try openAIModels(root, file: file)
        let index = list.firstIndex { isOwnEntry($0, opts) }
        var entry = index.flatMap { list[$0].objectValue } ?? JSONObject()
        setString(&entry, "id", opts.model)
        setIfMissing(&entry, "name", .text(BridgeEntry.providerName))
        setString(&entry, "baseUrl", opts.baseURL)
        setString(&entry, "envKey", apiKeyEnvName)
        setIfMissing(&entry, "generationConfig", .object(JSONObject(["timeout": .int(300_000)])))
        if let index {
            list[index] = .object(entry)
        } else {
            list.append(.object(entry))
        }
        providers["openai"] = .array(list)
        root["modelProviders"] = .object(providers)

        var env = try childObject(root, "env", in: file)
        setIfMissing(&env, apiKeyEnvName, .text(BridgeEntry.placeholderAPIKey))
        root["env"] = .object(env)

        if opts.setDefault {
            // Mirror what Qwen Code's /model picker persists for a provider model.
            var model = try childObject(root, "model", in: file)
            setString(&model, "name", opts.model)
            setString(&model, "baseUrl", opts.baseURL)
            root["model"] = .object(model)
            var security = try childObject(root, "security", in: file)
            var auth = try childObject(security, "auth", in: file)
            setString(&auth, "selectedType", "openai")
            security["auth"] = .object(auth)
            root["security"] = .object(security)
        }
        return EditNotes(summary: "\(opts.model) -> \(opts.baseURL) (modelProviders.openai)")
    }

    func unregister(from root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
        var notes = EditNotes(summary: "\(opts.model) (modelProviders.openai)")
        guard root["modelProviders"] != nil else { return notes }
        var (providers, list) = try openAIModels(root, file: file)
        guard list.contains(where: { isOwnEntry($0, opts) }) else { return notes }
        list.removeAll { isOwnEntry($0, opts) }
        providers["openai"] = .array(list)
        root["modelProviders"] = .object(providers)

        // Drop the placeholder key once no model entry refers to it any more.
        let stillReferenced = providers.entries.contains { bucket in
            (bucket.value.arrayValue ?? []).contains { $0.objectValue?["envKey"]?.stringValue == apiKeyEnvName }
        }
        if !stillReferenced, var env = root["env"]?.objectValue, env[apiKeyEnvName]?.stringValue == BridgeEntry.placeholderAPIKey {
            env[apiKeyEnvName] = nil
            root["env"] = .object(env)
        }
        if let model = root["model"]?.objectValue, model["name"]?.stringValue == opts.model, isLoopbackURL(model["baseUrl"]?.stringValue) {
            notes.warnings.append("the default \"model.name\" in \(file) still points at \(opts.model); pick another model with /model")
        }
        return notes
    }

    func registeredSummary(in root: JSONObject, _ opts: RegistrationOptions) -> String? {
        guard let list = root["modelProviders"]?.objectValue?["openai"]?.arrayValue,
              let entry = list.first(where: { isOwnEntry($0, opts) })?.objectValue
        else { return nil }
        let url = entry["baseUrl"]?.stringValue ?? "?"
        let model = root["model"]?.objectValue
        let isDefault = model?["name"]?.stringValue == opts.model && model?["baseUrl"]?.stringValue == url
        return "\(opts.model) -> \(url)\(isDefault ? ", default model" : "")"
    }

    func usageHints(_ opts: RegistrationOptions) -> [String] {
        [
            "start the bridge (\(opts.startCommand)), then: qwen --auth-type openai -m \(opts.model) \"<prompt>\"",
            "Qwen Code's system prompt and injected context exceed the on-device context window; the bridge cuts each request down to fit (--max-context-tokens, on by default)",
        ]
    }

    private func isOwnEntry(_ value: JSONValue, _ opts: RegistrationOptions) -> Bool {
        guard let entry = value.objectValue else { return false }
        return entry["id"]?.stringValue == opts.model && entry["envKey"]?.stringValue == apiKeyEnvName
    }

    private func openAIModels(_ root: JSONObject, file: String) throws -> (providers: JSONObject, list: [JSONValue]) {
        let providers = try childObject(root, "modelProviders", in: file)
        guard let value = providers["openai"] else { return (providers, []) }
        guard let list = value.arrayValue else {
            throw RegistrationError("\"modelProviders.openai\" in \(file) is not an array; refusing to overwrite it")
        }
        return (providers, list)
    }
}

import Foundation

private let openAICompatiblePackage = "@opencode/ai/providers/openai-compatible"

/// OpenCode2: `providers.<provider>` in ~/.config/opencode/opencode.json (v2 schema).
///
/// The model entry declares no `limit` on purpose. OpenCode2 compacts a
/// session once its own estimate reaches the declared window, and its Build
/// agent's prompt and tool list alone are estimated above 4,096 tokens: with
/// the real window declared it summarised a one-line question away before the
/// first answer. Without a limit it never compacts by itself, and the bridge
/// cuts each request down to fit.
struct OpenCodeIntegration: Integration {
    func configLocation(_ opts: RegistrationOptions) -> (directory: URL, fileName: String) {
        let directory: URL
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            directory = URL(fileURLWithPath: xdg).appendingPathComponent("opencode")
        } else {
            directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/opencode")
        }
        return (directory, "opencode.json")
    }

    func uneditableReason(directory: URL) -> String? {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: directory.appendingPathComponent("opencode.json").path),
              fileManager.fileExists(atPath: directory.appendingPathComponent("opencode.jsonc").path)
        else { return nil }
        return "uses opencode.jsonc (comments cannot be preserved); add the entry by hand"
    }

    func register(in root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
        var providers = try childObject(root, "providers", in: file)
        var entry = JSONObject()
        if let existing = providers[opts.provider] {
            guard let object = existing.objectValue, isOwnProvider(object) else {
                throw RegistrationError("provider \"\(opts.provider)\" already exists in \(file) and is not a local bridge entry; pick another id with --provider")
            }
            entry = object
        }
        setIfMissing(&entry, "name", .text(BridgeEntry.providerName))
        setString(&entry, "package", openAICompatiblePackage)
        var settings = try childObject(entry, "settings", in: file)
        setString(&settings, "baseURL", opts.baseURL)
        setIfMissing(&settings, "apiKey", .text(BridgeEntry.placeholderAPIKey))
        entry["settings"] = .object(settings)
        var models = try childObject(entry, "models", in: file)
        var model = try childObject(models, opts.model, in: file)
        setIfMissing(&model, "name", .text(BridgeEntry.modelName))
        setString(&model, "modelID", opts.model)
        models[opts.model] = .object(model)
        entry["models"] = .object(models)
        providers[opts.provider] = .object(entry)
        root["providers"] = .object(providers)
        if opts.setDefault { setString(&root, "model", "\(opts.provider)/\(opts.model)") }
        return EditNotes(summary: "\(opts.provider)/\(opts.model) -> \(opts.baseURL)")
    }

    func unregister(from root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
        var notes = EditNotes(summary: "\(opts.provider)/\(opts.model)")
        guard var providers = root["providers"]?.objectValue, let existing = providers[opts.provider] else { return notes }
        guard var entry = existing.objectValue, isOwnProvider(entry) else {
            throw RegistrationError("provider \"\(opts.provider)\" in \(file) is not a local bridge entry; leaving it untouched")
        }
        var models = entry["models"]?.objectValue ?? JSONObject()
        guard models[opts.model] != nil || models.isEmpty else { return notes }
        models[opts.model] = nil
        if models.isEmpty {
            providers[opts.provider] = nil
        } else {
            entry["models"] = .object(models)
            providers[opts.provider] = .object(entry)
        }
        root["providers"] = .object(providers)
        if root["model"]?.stringValue == "\(opts.provider)/\(opts.model)" {
            notes.warnings.append("the default \"model\" in \(file) still points at \(opts.provider)/\(opts.model); pick another default")
        }
        return notes
    }

    func registeredSummary(in root: JSONObject, _ opts: RegistrationOptions) -> String? {
        guard let entry = root["providers"]?.objectValue?[opts.provider]?.objectValue,
              isOwnProvider(entry),
              entry["models"]?.objectValue?[opts.model] != nil
        else { return nil }
        let url = entry["settings"]?.objectValue?["baseURL"]?.stringValue ?? "?"
        let isDefault = root["model"]?.stringValue == "\(opts.provider)/\(opts.model)"
        return "\(opts.provider)/\(opts.model) -> \(url)\(isDefault ? ", default model" : "")"
    }

    func usageHints(_ opts: RegistrationOptions) -> [String] {
        [
            "start the bridge (\(opts.startCommand)), then: opencode2 run --model \(opts.provider)/\(opts.model) \"<prompt>\"",
            "the entry declares no context limit, so OpenCode2 does not compact the session by itself; the bridge cuts each request down to fit (--max-context-tokens, on by default)",
        ]
    }

    private func isOwnProvider(_ entry: JSONObject) -> Bool {
        isLoopbackURL(entry["settings"]?.objectValue?["baseURL"]?.stringValue)
    }
}

import Foundation
import FoundationModels

// Registers the local bridge as a model provider in other tools' config files.
//
// Every edit goes through the same pipeline: parse into an order-preserving
// tree, touch only our own entry, and write back atomically after a backup.
// Nothing outside the entry we manage is read out, printed, or reordered.

enum RegistrationTarget: String, CaseIterable {
    case opencode2
    case qwen
    case aside

    var label: String {
        switch self {
        case .opencode2: return "OpenCode2"
        case .qwen: return "Qwen Code"
        case .aside: return "Aside"
        }
    }

    static func parse(_ raw: String) -> [RegistrationTarget]? {
        switch raw.lowercased() {
        case "opencode2", "opencode": return [.opencode2]
        case "qwen", "qwen-code": return [.qwen]
        case "aside": return [.aside]
        case "all": return RegistrationTarget.allCases
        default: return nil
        }
    }
}

struct RegistrationOptions {
    enum Action { case register, unregister }

    var action: Action = .register
    var targets: [RegistrationTarget] = []
    /// `all` skips tools that are not installed instead of failing on them.
    var isAll = false
    var port: UInt16 = 11435
    var provider = "apple"
    var model = canonicalModelID
    var dryRun = false
    var setDefault = false
    var configPath: String?
    var asideAccount = "0"

    var baseURL: String { "http://127.0.0.1:\(port)/v1" }
}

struct RegistrationError: Error, CustomStringConvertible {
    let description: String
    /// True when the file itself cannot be edited (unreadable, JSONC, ...), so
    /// the caller should show the entry for the user to add by hand.
    let needsManualEdit: Bool

    init(_ description: String, needsManualEdit: Bool = false) {
        self.description = description
        self.needsManualEdit = needsManualEdit
    }
}

private let providerDisplayName = "Apple Intelligence (on-device)"
private let modelDisplayName = "Apple Intelligence (FoundationModels)"
private let placeholderAPIKey = "local"
private let openCodePackage = "@opencode/ai/providers/openai-compatible"
private let qwenEnvKey = "APPLE_INTELLIGENCE_API_KEY"
private let asideAPI = "openai-completions"
/// Aside refuses any model whose declared window is below what its own agent
/// prompt needs ("Context window too small for Aside (needs 25,122 tokens)"),
/// which rules out the real 4,096-token window. The entry therefore declares
/// this larger window and relies on the bridge's --compact-system and
/// --max-context-chars flags to cut each request down to what the model fits.
private let asideDeclaredContextWindow = 65_536
private let backupSuffix = ".bak.apple-intelligence-bridge"

/// Provider ids Aside reserves for its built-in providers and local presets.
private let asideReservedProviders: Set<String> = [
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

private func isLoopbackURL(_ raw: String?) -> Bool {
    guard let raw, let host = URLComponents(string: raw)?.host?.lowercased() else { return false }
    return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
}

private func displayPath(_ url: URL) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let path = url.path
    return path.hasPrefix(home + "/") ? "~" + String(path.dropFirst(home.count)) : path
}

private func isDirectory(_ url: URL) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
}

// MARK: - Tree helpers

private func childObject(_ parent: JSONObject, _ key: String, in file: String) throws -> JSONObject {
    guard let value = parent[key] else { return JSONObject() }
    guard let object = value.objectValue else {
        throw RegistrationError("\"\(key)\" in \(file) is not an object; refusing to overwrite it")
    }
    return object
}

/// Assigns only when the decoded value differs, so an unchanged entry keeps
/// its original spelling and a repeat run produces a byte-identical file.
private func setString(_ object: inout JSONObject, _ key: String, _ value: String) {
    if object[key]?.stringValue != value { object[key] = .text(value) }
}

private func setIfMissing(_ object: inout JSONObject, _ key: String, _ value: JSONValue) {
    if object[key] == nil { object[key] = value }
}

// MARK: - Config documents

private struct ConfigDocument {
    let url: URL
    let exists: Bool
    let originalText: String
    var root: JSONObject
    private let indent: String
    private let trailingNewline: Bool

    static func load(_ url: URL) throws -> ConfigDocument {
        let file = displayPath(url)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ConfigDocument(url: url, exists: false, originalText: "", root: JSONObject(), indent: "  ", trailingNewline: true)
        }
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw RegistrationError("cannot read \(file)")
        }
        let text = String(decoding: data, as: UTF8.self)
        if text.allSatisfy(\.isWhitespace) {
            return ConfigDocument(url: url, exists: true, originalText: text, root: JSONObject(), indent: "  ", trailingNewline: true)
        }
        let parsed: JSONValue
        do {
            parsed = try JSONParser.parse(data)
        } catch {
            throw RegistrationError("cannot parse \(file): \(error)", needsManualEdit: true)
        }
        guard let root = parsed.objectValue else {
            throw RegistrationError("\(file) is not a JSON object", needsManualEdit: true)
        }
        return ConfigDocument(
            url: url, exists: true, originalText: text, root: root,
            indent: JSONWriter.detectIndent(in: text), trailingNewline: text.hasSuffix("\n"))
    }

    func rendered() -> String {
        JSONWriter(indent: indent).serialize(.object(root), trailingNewline: trailingNewline)
    }

    /// False when the file is not in the standard pretty-printed layout, in
    /// which case saving normalizes its whitespace (content is unaffected).
    var isCanonicalLayout: Bool {
        guard exists, let reparsed = try? JSONParser.parse(Data(originalText.utf8)) else { return true }
        return JSONWriter(indent: indent).serialize(reparsed, trailingNewline: trailingNewline) == originalText
    }

    /// Backs up the current file, then replaces it atomically, keeping its
    /// permissions. Returns the backup location when one was made.
    func save(_ text: String) throws -> URL? {
        let target = url.resolvingSymlinksInPath()
        var mode: mode_t = 0o600
        var backup: URL?
        if exists {
            var info = stat()
            guard stat(target.path, &info) == 0 else { throw RegistrationError("cannot stat \(displayPath(target))") }
            mode = info.st_mode & 0o7777
            // The tool that owns this file may have rewritten it since we read it.
            guard let current = FileManager.default.contents(atPath: target.path),
                  String(decoding: current, as: UTF8.self) == originalText
            else { throw RegistrationError("\(displayPath(target)) changed while editing; re-run the command") }
            let backupURL = URL(fileURLWithPath: target.path + backupSuffix)
            try? FileManager.default.removeItem(at: backupURL)
            do {
                try FileManager.default.copyItem(at: target, to: backupURL)
            } catch {
                throw RegistrationError("cannot back up \(displayPath(target)): \(error.localizedDescription)")
            }
            chmod(backupURL.path, mode)
            backup = backupURL
        }

        let tempPath = target.path + ".tmp.\(getpid())"
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw RegistrationError("cannot create \(tempPath): \(String(cString: strerror(errno)))") }
        let bytes = Array(text.utf8)
        var offset = 0
        var failure: String?
        while offset < bytes.count, failure == nil {
            let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR { continue }
                failure = String(cString: strerror(errno))
            } else {
                offset += written
            }
        }
        if failure == nil, fchmod(fd, mode) != 0 || fsync(fd) != 0 { failure = String(cString: strerror(errno)) }
        close(fd)
        if failure == nil, rename(tempPath, target.path) != 0 { failure = String(cString: strerror(errno)) }
        if let failure {
            unlink(tempPath)
            throw RegistrationError("cannot write \(displayPath(target)): \(failure)")
        }
        return backup
    }
}

// MARK: - Targets

private struct ResolvedConfig {
    let url: URL
    /// Set when the tool does not look installed, with the reason to show.
    let missingReason: String?
}

private func resolveConfig(_ target: RegistrationTarget, _ opts: RegistrationOptions) -> ResolvedConfig {
    if let custom = opts.configPath {
        let url = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        let parent = url.deletingLastPathComponent()
        return ResolvedConfig(url: url, missingReason: isDirectory(parent) ? nil : "no directory \(displayPath(parent))")
    }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let dir: URL
    let file: String
    switch target {
    case .opencode2:
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            dir = URL(fileURLWithPath: xdg).appendingPathComponent("opencode")
        } else {
            dir = home.appendingPathComponent(".config/opencode")
        }
        file = "opencode.json"
    case .qwen:
        dir = home.appendingPathComponent(".qwen")
        file = "settings.json"
    case .aside:
        dir = home.appendingPathComponent(".aside/u/\(opts.asideAccount)")
        file = "models.json"
    }
    let url = dir.appendingPathComponent(file)
    if !isDirectory(dir) {
        return ResolvedConfig(url: url, missingReason: "not installed (no \(displayPath(dir)))")
    }
    if target == .opencode2, !FileManager.default.fileExists(atPath: url.path),
       FileManager.default.fileExists(atPath: dir.appendingPathComponent("opencode.jsonc").path) {
        return ResolvedConfig(url: url, missingReason: "uses opencode.jsonc (comments cannot be preserved); add the entry by hand")
    }
    return ResolvedConfig(url: url, missingReason: nil)
}

/// What an edit left behind, beyond the tree change itself.
private struct EditNotes {
    var summary = ""
    var warnings: [String] = []
}

// OpenCode2: providers.<provider> in ~/.config/opencode/opencode.json (v2 schema).

private func isOwnOpenCodeProvider(_ entry: JSONObject) -> Bool {
    isLoopbackURL(entry["settings"]?.objectValue?["baseURL"]?.stringValue)
}

private func registerOpenCode(_ root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
    var providers = try childObject(root, "providers", in: file)
    var entry = JSONObject()
    if let existing = providers[opts.provider] {
        guard let object = existing.objectValue, isOwnOpenCodeProvider(object) else {
            throw RegistrationError("provider \"\(opts.provider)\" already exists in \(file) and is not a local bridge entry; pick another id with --provider")
        }
        entry = object
    }
    setIfMissing(&entry, "name", .text(providerDisplayName))
    setString(&entry, "package", openCodePackage)
    var settings = try childObject(entry, "settings", in: file)
    setString(&settings, "baseURL", opts.baseURL)
    setIfMissing(&settings, "apiKey", .text(placeholderAPIKey))
    entry["settings"] = .object(settings)
    var models = try childObject(entry, "models", in: file)
    var model = try childObject(models, opts.model, in: file)
    setIfMissing(&model, "name", .text(modelDisplayName))
    setString(&model, "modelID", opts.model)
    models[opts.model] = .object(model)
    entry["models"] = .object(models)
    providers[opts.provider] = .object(entry)
    root["providers"] = .object(providers)
    if opts.setDefault { setString(&root, "model", "\(opts.provider)/\(opts.model)") }
    return EditNotes(summary: "\(opts.provider)/\(opts.model) -> \(opts.baseURL)")
}

private func unregisterOpenCode(_ root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
    var notes = EditNotes(summary: "\(opts.provider)/\(opts.model)")
    guard var providers = root["providers"]?.objectValue, let existing = providers[opts.provider] else { return notes }
    guard var entry = existing.objectValue, isOwnOpenCodeProvider(entry) else {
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

private func openCodeStatus(_ root: JSONObject, _ opts: RegistrationOptions) -> String? {
    guard let entry = root["providers"]?.objectValue?[opts.provider]?.objectValue,
          isOwnOpenCodeProvider(entry),
          entry["models"]?.objectValue?[opts.model] != nil
    else { return nil }
    let url = entry["settings"]?.objectValue?["baseURL"]?.stringValue ?? "?"
    let isDefault = root["model"]?.stringValue == "\(opts.provider)/\(opts.model)"
    return "\(opts.provider)/\(opts.model) -> \(url)\(isDefault ? ", default model" : "")"
}

// Qwen Code: an entry in modelProviders.openai[] of ~/.qwen/settings.json. The
// key is read from the env var named by envKey, so a placeholder goes in "env".

private func isOwnQwenEntry(_ value: JSONValue, _ opts: RegistrationOptions) -> Bool {
    guard let entry = value.objectValue else { return false }
    return entry["id"]?.stringValue == opts.model && entry["envKey"]?.stringValue == qwenEnvKey
}

private func qwenModels(_ root: JSONObject, file: String) throws -> (providers: JSONObject, list: [JSONValue]) {
    let providers = try childObject(root, "modelProviders", in: file)
    guard let value = providers["openai"] else { return (providers, []) }
    guard let list = value.arrayValue else {
        throw RegistrationError("\"modelProviders.openai\" in \(file) is not an array; refusing to overwrite it")
    }
    return (providers, list)
}

private func registerQwen(_ root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
    var (providers, list) = try qwenModels(root, file: file)
    let index = list.firstIndex { isOwnQwenEntry($0, opts) }
    var entry = index.flatMap { list[$0].objectValue } ?? JSONObject()
    setString(&entry, "id", opts.model)
    setIfMissing(&entry, "name", .text(providerDisplayName))
    setString(&entry, "baseUrl", opts.baseURL)
    setString(&entry, "envKey", qwenEnvKey)
    setIfMissing(&entry, "generationConfig", .object(JSONObject(["timeout": .int(300_000)])))
    if let index {
        list[index] = .object(entry)
    } else {
        list.append(.object(entry))
    }
    providers["openai"] = .array(list)
    root["modelProviders"] = .object(providers)

    var env = try childObject(root, "env", in: file)
    setIfMissing(&env, qwenEnvKey, .text(placeholderAPIKey))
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

private func unregisterQwen(_ root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
    var notes = EditNotes(summary: "\(opts.model) (modelProviders.openai)")
    guard root["modelProviders"] != nil else { return notes }
    var (providers, list) = try qwenModels(root, file: file)
    guard list.contains(where: { isOwnQwenEntry($0, opts) }) else { return notes }
    list.removeAll { isOwnQwenEntry($0, opts) }
    providers["openai"] = .array(list)
    root["modelProviders"] = .object(providers)

    // Drop the placeholder key once no model entry refers to it any more.
    let stillReferenced = providers.entries.contains { bucket in
        (bucket.value.arrayValue ?? []).contains { $0.objectValue?["envKey"]?.stringValue == qwenEnvKey }
    }
    if !stillReferenced, var env = root["env"]?.objectValue, env[qwenEnvKey]?.stringValue == placeholderAPIKey {
        env[qwenEnvKey] = nil
        root["env"] = .object(env)
    }
    if let model = root["model"]?.objectValue, model["name"]?.stringValue == opts.model, isLoopbackURL(model["baseUrl"]?.stringValue) {
        notes.warnings.append("the default \"model.name\" in \(file) still points at \(opts.model); pick another model with /model")
    }
    return notes
}

private func qwenStatus(_ root: JSONObject, _ opts: RegistrationOptions) -> String? {
    guard let list = root["modelProviders"]?.objectValue?["openai"]?.arrayValue,
          let entry = list.first(where: { isOwnQwenEntry($0, opts) })?.objectValue
    else { return nil }
    let url = entry["baseUrl"]?.stringValue ?? "?"
    let model = root["model"]?.objectValue
    let isDefault = model?["name"]?.stringValue == opts.model && model?["baseUrl"]?.stringValue == url
    return "\(opts.model) -> \(url)\(isDefault ? ", default model" : "")"
}

// Aside: providers.<provider> in ~/.aside/u/<account>/models.json, the
// pi-compatible custom provider file behind Settings > Models > Providers >
// Connect > Add custom provider.

private func isOwnAsideProvider(_ entry: JSONObject) -> Bool {
    isLoopbackURL(entry["baseUrl"]?.stringValue) && (entry["api"]?.stringValue ?? asideAPI) == asideAPI
}

private func registerAside(_ root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
    guard !asideReservedProviders.contains(opts.provider) else {
        throw RegistrationError("\"\(opts.provider)\" is a built-in Aside provider id; pick another id with --provider")
    }
    var providers = try childObject(root, "providers", in: file)
    var entry = JSONObject()
    if let existing = providers[opts.provider] {
        guard let object = existing.objectValue, isOwnAsideProvider(object) else {
            throw RegistrationError("provider \"\(opts.provider)\" already exists in \(file) and is not a local bridge entry; pick another id with --provider")
        }
        entry = object
    }
    setIfMissing(&entry, "name", .text(providerDisplayName))
    setString(&entry, "baseUrl", opts.baseURL)
    setString(&entry, "api", asideAPI)
    setIfMissing(&entry, "apiKey", .text(placeholderAPIKey))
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
    setIfMissing(&model, "name", .text(modelDisplayName))
    setIfMissing(&model, "reasoning", .bool(false))
    setIfMissing(&model, "input", .array([.text("text")]))
    setIfMissing(&model, "contextWindow", .int(asideDeclaredContextWindow))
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

private func unregisterAside(_ root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
    let notes = EditNotes(summary: "\(opts.provider)/\(opts.model) (account u\(opts.asideAccount))")
    guard var providers = root["providers"]?.objectValue, let existing = providers[opts.provider] else { return notes }
    guard var entry = existing.objectValue, isOwnAsideProvider(entry) else {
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

private func asideStatus(_ root: JSONObject, _ opts: RegistrationOptions) -> String? {
    guard let entry = root["providers"]?.objectValue?[opts.provider]?.objectValue,
          isOwnAsideProvider(entry),
          (entry["models"]?.arrayValue ?? []).contains(where: { $0.objectValue?["id"]?.stringValue == opts.model })
    else { return nil }
    return "\(opts.provider)/\(opts.model) -> \(entry["baseUrl"]?.stringValue ?? "?") (account u\(opts.asideAccount))"
}

private func applyEdit(_ target: RegistrationTarget, _ root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
    switch (target, opts.action) {
    case (.opencode2, .register): return try registerOpenCode(&root, opts, file: file)
    case (.opencode2, .unregister): return try unregisterOpenCode(&root, opts, file: file)
    case (.qwen, .register): return try registerQwen(&root, opts, file: file)
    case (.qwen, .unregister): return try unregisterQwen(&root, opts, file: file)
    case (.aside, .register): return try registerAside(&root, opts, file: file)
    case (.aside, .unregister): return try unregisterAside(&root, opts, file: file)
    }
}

/// The entry a registration writes, as a standalone document. Shown on
/// --dry-run and whenever a config cannot be edited automatically; for Aside
/// it is exactly the JSON its "Add custom provider" dialog accepts.
private func entryPreview(_ target: RegistrationTarget, _ opts: RegistrationOptions) -> String? {
    var registerOpts = opts
    registerOpts.action = .register
    registerOpts.setDefault = false
    var root = JSONObject()
    guard (try? applyEdit(target, &root, registerOpts, file: "config")) != nil else { return nil }
    return JSONWriter().serialize(.object(root), trailingNewline: false)
}

private func usageHint(_ target: RegistrationTarget, _ opts: RegistrationOptions) -> [String] {
    let start = "apple-intelligence-bridge --port \(opts.port)"
    switch target {
    case .opencode2:
        return ["start the bridge (\(start)), then: opencode2 run --model \(opts.provider)/\(opts.model) \"<prompt>\""]
    case .qwen:
        return [
            "start the bridge (\(start) --compact-system --max-context-chars 8000), then: qwen --auth-type openai -m \(opts.model) \"<prompt>\"",
            "both flags are needed: Qwen Code's system prompt and injected context exceed the on-device context window",
        ]
    case .aside:
        return [
            "start the bridge (\(start) --compact-system --max-context-chars 8000), then pick \(opts.provider)/\(opts.model) in Aside or: aside -m \(opts.provider)/\(opts.model) \"<prompt>\"",
            "both flags are needed: the entry declares a \(asideDeclaredContextWindow)-token window because Aside rejects smaller models, and the bridge trims each request to the real one",
            "text answers only: Aside's browser actions need tool calling, which the bridge does not provide",
            "same entry via the UI: Settings > Models > Providers > Connect > Add custom provider (paste the JSON from --dry-run)",
        ]
    }
}

// MARK: - Commands

/// Runs register/unregister for every requested target. Returns the process exit code.
func runRegistration(_ opts: RegistrationOptions) -> Int32 {
    var failed = false
    let registering = opts.action == .register
    for target in opts.targets {
        let name = target.rawValue
        let resolved = resolveConfig(target, opts)
        let file = displayPath(resolved.url)
        if let reason = resolved.missingReason {
            if opts.isAll {
                print("\(name): skipped, \(reason)")
            } else {
                failed = true
                printError("\(name): \(reason)")
            }
            continue
        }
        do {
            var document = try ConfigDocument.load(resolved.url)
            let notes = try applyEdit(target, &document.root, opts, file: file)
            let text = document.rendered()
            let changed = text != document.originalText
            if !changed {
                print("\(name): \(registering ? "already registered" : "not registered"), nothing to do (\(notes.summary))")
                print("  config: \(file)")
            } else if opts.dryRun {
                let verb = registering ? (document.exists ? "would register" : "would create config and register") : "would unregister"
                print("\(name): \(verb) \(notes.summary) [dry run, nothing written]")
                print("  config: \(file)")
            } else {
                let backup = try document.save(text)
                print("\(name): \(registering ? "registered" : "unregistered") \(notes.summary)")
                print("  config: \(file)" + (backup.map { " (backup: \($0.lastPathComponent))" } ?? " (created)"))
            }
            if changed, !document.isCanonicalLayout {
                print("  note: \(file) was not in standard 2-space JSON layout; whitespace \(opts.dryRun ? "would be" : "was") normalized")
            }
            for warning in notes.warnings { print("  warning: \(warning)") }
            if registering {
                if opts.dryRun, let preview = entryPreview(target, opts) {
                    print("  entry:")
                    for line in preview.split(separator: "\n", omittingEmptySubsequences: false) { print("    \(line)") }
                }
                for hint in usageHint(target, opts) { print("  \(hint)") }
            }
        } catch {
            failed = true
            printError("\(name): \(error)")
            if registering, (error as? RegistrationError)?.needsManualEdit == true, let preview = entryPreview(target, opts) {
                printError("add this to \(file) by hand:\n\(preview)")
            }
        }
    }
    return failed ? 1 : 0
}

/// Prints one line per tool saying whether the bridge is registered there.
func printIntegrationStatus(_ opts: RegistrationOptions) async {
    print("integrations (provider: \(opts.provider), model: \(opts.model)):")
    for target in RegistrationTarget.allCases {
        let label = "\(target.rawValue):".padding(toLength: 11, withPad: " ", startingAt: 0)
        let resolved = resolveConfig(target, opts)
        if let reason = resolved.missingReason {
            print("  \(label)\(reason)")
            continue
        }
        do {
            let root = try ConfigDocument.load(resolved.url).root
            let state: String?
            switch target {
            case .opencode2: state = openCodeStatus(root, opts)
            case .qwen: state = qwenStatus(root, opts)
            case .aside: state = asideStatus(root, opts)
            }
            print("  \(label)\(state.map { "registered (\($0))" } ?? "not registered")")
        } catch {
            print("  \(label)unknown (\(error))")
        }
    }
    let label = "bridge:".padding(toLength: 11, withPad: " ", startingAt: 0)
    print("  \(label)\(await bridgeHealth(port: opts.port))")
}

private func bridgeHealth(port: UInt16) async -> String {
    let address = "127.0.0.1:\(port)"
    guard let url = URL(string: "http://\(address)/health") else { return "not running on \(address)" }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 2
    configuration.connectionProxyDictionary = [:]
    var request = URLRequest(url: url)
    request.timeoutInterval = 2
    guard let (data, _) = try? await URLSession(configuration: configuration).data(for: request),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let status = object["status"] as? String
    else { return "not running on \(address)" }
    return "running on \(address) (\(status))"
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
}

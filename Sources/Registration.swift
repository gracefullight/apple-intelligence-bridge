import Foundation

// Registers the local bridge as a model provider in other tools' config files.
//
// Every edit goes through the same pipeline: parse into an order-preserving
// tree, touch only our own entry, and write back atomically after a backup.
// Nothing outside the entry we manage is read out, printed, or reordered.

enum RegistrationTarget: String, CaseIterable {
    case opencode2
    case qwen
    case aside

    static func parse(_ raw: String) -> [RegistrationTarget]? {
        switch raw.lowercased() {
        case "opencode2", "opencode": return [.opencode2]
        case "qwen", "qwen-code": return [.qwen]
        case "aside": return [.aside]
        case "all": return RegistrationTarget.allCases
        default: return nil
        }
    }

    var integration: any Integration {
        switch self {
        case .opencode2: return OpenCodeIntegration()
        case .qwen: return QwenIntegration()
        case .aside: return AsideIntegration()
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
    var startCommand: String { "apple-intelligence-bridge --port \(port)" }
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

/// A tool whose config file the bridge can add itself to as a model provider.
/// Edits work on the parsed tree and must touch nothing but the bridge's entry.
protocol Integration {
    /// The directory that exists when the tool is installed, and the config file inside it.
    func configLocation(_ opts: RegistrationOptions) -> (directory: URL, fileName: String)
    /// Why the installed tool's config cannot be edited automatically, if it cannot.
    func uneditableReason(directory: URL) -> String?
    func register(in root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes
    func unregister(from root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes
    /// One-line description of the registered entry, or nil when there is none.
    func registeredSummary(in root: JSONObject, _ opts: RegistrationOptions) -> String?
    func usageHints(_ opts: RegistrationOptions) -> [String]
}

extension Integration {
    func uneditableReason(directory: URL) -> String? { nil }
}

/// What an edit left behind, beyond the tree change itself.
struct EditNotes {
    var summary = ""
    var warnings: [String] = []
}

/// Names and the placeholder key shared by every tool's entry.
enum BridgeEntry {
    static let providerName = "Apple Intelligence (on-device)"
    static let modelName = "Apple Intelligence (FoundationModels)"
    static let placeholderAPIKey = "local"
}

func isLoopbackURL(_ raw: String?) -> Bool {
    guard let raw, let host = URLComponents(string: raw)?.host?.lowercased() else { return false }
    return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
}

func childObject(_ parent: JSONObject, _ key: String, in file: String) throws -> JSONObject {
    guard let value = parent[key] else { return JSONObject() }
    guard let object = value.objectValue else {
        throw RegistrationError("\"\(key)\" in \(file) is not an object; refusing to overwrite it")
    }
    return object
}

/// Assigns only when the decoded value differs, so an unchanged entry keeps
/// its original spelling and a repeat run produces a byte-identical file.
func setString(_ object: inout JSONObject, _ key: String, _ value: String) {
    if object[key]?.stringValue != value { object[key] = .text(value) }
}

func setIfMissing(_ object: inout JSONObject, _ key: String, _ value: JSONValue) {
    if object[key] == nil { object[key] = value }
}

private func isDirectory(_ url: URL) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
}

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
    let integration = target.integration
    let location = integration.configLocation(opts)
    let url = location.directory.appendingPathComponent(location.fileName)
    if !isDirectory(location.directory) {
        return ResolvedConfig(url: url, missingReason: "not installed (no \(displayPath(location.directory)))")
    }
    return ResolvedConfig(url: url, missingReason: integration.uneditableReason(directory: location.directory))
}

private func applyEdit(_ target: RegistrationTarget, _ root: inout JSONObject, _ opts: RegistrationOptions, file: String) throws -> EditNotes {
    switch opts.action {
    case .register: return try target.integration.register(in: &root, opts, file: file)
    case .unregister: return try target.integration.unregister(from: &root, opts, file: file)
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

/// Applies the requested edit to one tool's config and prints what happened.
private func editConfig(of target: RegistrationTarget, at url: URL, _ opts: RegistrationOptions) throws {
    let name = target.rawValue
    let file = displayPath(url)
    let registering = opts.action == .register
    var document = try ConfigDocument.load(url)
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
        for hint in target.integration.usageHints(opts) { print("  \(hint)") }
    }
}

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
            try editConfig(of: target, at: resolved.url, opts)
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
            let state = target.integration.registeredSummary(in: root, opts)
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

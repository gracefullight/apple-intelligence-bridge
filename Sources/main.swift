import Foundation

let bridgeVersion = "1.0.0"
let canonicalModelID = "apple-intelligence"
let modelAliases: Set<String> = ["apple-intelligence", "foundation-model", "system-language-model", "default"]

struct BridgeConfig: Sendable {
    var port: UInt16 = 11435
    var host: String = "127.0.0.1"
    var compactSystem = false
    var maxContextChars = 0
}

func logNotice(_ message: String) {
    FileHandle.standardError.write(Data("[apple-intelligence-bridge] \(message)\n".utf8))
}

enum CLIUsageError: Error, CustomStringConvertible {
    case unknownFlag(String)
    case missingValue(String)
    case invalidValue(String, String)
    case nonLoopbackHost(String)
    case missingTarget(String)
    case unknownTarget(String)
    case unexpectedArgument(String)
    case unsupportedModel(String)
    case conflict(String)

    var description: String {
        switch self {
        case .unknownFlag(let f): return "unknown flag: \(f)"
        case .missingValue(let f): return "missing value for \(f)"
        case .invalidValue(let f, let v): return "invalid value for \(f): \(v)"
        case .nonLoopbackHost(let h): return "only loopback hosts are allowed (127.0.0.1 or localhost), got: \(h)"
        case .missingTarget(let c): return "\(c) needs a target: opencode2, qwen, aside or all"
        case .unknownTarget(let t): return "unknown target: \(t) (expected opencode2, qwen, aside or all)"
        case .unexpectedArgument(let a): return "unexpected argument: \(a)"
        case .unsupportedModel(let m): return "unsupported model id: \(m) (the bridge serves: \(modelAliases.sorted().joined(separator: ", ")))"
        case .conflict(let m): return m
        }
    }
}

struct CLIOptions {
    enum Mode { case help, version, status, diag, prompt, serve, registration }
    var mode: Mode = .help
    var promptText: String?
    var systemText: String?
    var config = BridgeConfig()
    var registration = RegistrationOptions()
}

/// Parses `register`, `unregister` and `status`, which take their own flags.
func parseSubcommand(_ args: [String]) throws -> CLIOptions {
    var opts = CLIOptions()
    let command = args[0]
    let isStatus = command == "status"
    let isRegister = command == "register"
    opts.mode = isStatus ? .status : .registration
    opts.registration.action = isRegister ? .register : .unregister
    var targetSeen = false
    var i = 1
    func nextValue(_ flag: String) throws -> String {
        i += 1
        guard i < args.count else { throw CLIUsageError.missingValue(flag) }
        return args[i]
    }
    func identifier(_ flag: String) throws -> String {
        let raw = try nextValue(flag)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !raw.isEmpty, raw.unicodeScalars.allSatisfy(allowed.contains) else { throw CLIUsageError.invalidValue(flag, raw) }
        return raw
    }
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--help", "-h":
            opts.mode = .help
            return opts
        case "--port" where isRegister || isStatus:
            let raw = try nextValue(arg)
            guard let p = UInt16(raw), p > 0 else { throw CLIUsageError.invalidValue(arg, raw) }
            opts.registration.port = p
        case "--provider": opts.registration.provider = try identifier(arg)
        case "--model":
            let raw = try nextValue(arg)
            guard modelAliases.contains(raw) else { throw CLIUsageError.unsupportedModel(raw) }
            opts.registration.model = raw
        case "--account": opts.registration.asideAccount = try identifier(arg)
        case "--dry-run" where !isStatus: opts.registration.dryRun = true
        case "--set-default" where isRegister: opts.registration.setDefault = true
        case "--config" where !isStatus: opts.registration.configPath = try nextValue(arg)
        default:
            if arg.hasPrefix("-") { throw CLIUsageError.unknownFlag(arg) }
            guard !isStatus, !targetSeen else { throw CLIUsageError.unexpectedArgument(arg) }
            guard let targets = RegistrationTarget.parse(arg) else { throw CLIUsageError.unknownTarget(arg) }
            opts.registration.targets = targets
            opts.registration.isAll = targets.count > 1
            targetSeen = true
        }
        i += 1
    }
    if !isStatus {
        guard targetSeen else { throw CLIUsageError.missingTarget(command) }
        if opts.registration.isAll, opts.registration.configPath != nil {
            throw CLIUsageError.conflict("--config needs a single target, not all")
        }
    }
    return opts
}

func parseCLI(_ args: [String]) throws -> CLIOptions {
    if let first = args.first, ["register", "unregister", "status"].contains(first) {
        return try parseSubcommand(args)
    }
    var opts = CLIOptions()
    var i = 0
    func nextValue(_ flag: String) throws -> String {
        i += 1
        guard i < args.count else { throw CLIUsageError.missingValue(flag) }
        return args[i]
    }
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--help", "-h": opts.mode = .help
        case "--version", "-v": opts.mode = .version
        case "--status": opts.mode = .status
        case "--diag": opts.mode = .diag
        case "--prompt":
            opts.promptText = try nextValue(arg)
            opts.mode = .prompt
        case "--system": opts.systemText = try nextValue(arg)
        case "--port":
            let raw = try nextValue(arg)
            guard let p = UInt16(raw), p > 0 else { throw CLIUsageError.invalidValue(arg, raw) }
            opts.config.port = p
            opts.mode = .serve
        case "--host":
            let h = try nextValue(arg)
            guard h == "127.0.0.1" || h == "localhost" else { throw CLIUsageError.nonLoopbackHost(h) }
            opts.config.host = "127.0.0.1"
            opts.mode = .serve
        case "--compact-system": opts.config.compactSystem = true
        case "--max-context-chars":
            let raw = try nextValue(arg)
            guard let n = Int(raw), n >= 0 else { throw CLIUsageError.invalidValue(arg, raw) }
            opts.config.maxContextChars = n
        case "--serve": opts.mode = .serve
        default: throw CLIUsageError.unknownFlag(arg)
        }
        i += 1
    }
    return opts
}

let usageText = """
apple-intelligence-bridge \(bridgeVersion)
OpenAI-compatible local bridge for macOS on-device Apple Intelligence (FoundationModels).

USAGE:
  apple-intelligence-bridge --status
  apple-intelligence-bridge --diag
  apple-intelligence-bridge --prompt "<text>" [--system "<text>"]
  apple-intelligence-bridge [--port 11435] [--host 127.0.0.1]
                            [--compact-system] [--max-context-chars <n>]
  apple-intelligence-bridge register <opencode2|qwen|aside|all> [--port <n>]
                            [--provider <id>] [--model <id>] [--set-default] [--dry-run]
  apple-intelligence-bridge unregister <opencode2|qwen|aside|all>
                            [--provider <id>] [--model <id>] [--dry-run]
  apple-intelligence-bridge status [--port <n>] [--provider <id>] [--model <id>]

COMMANDS:
  register <target>        Add the bridge as a model provider in another tool's config:
                             opencode2  ~/.config/opencode/opencode.json  (providers.<provider>)
                             qwen       ~/.qwen/settings.json             (modelProviders.openai[])
                             aside      ~/.aside/u/<account>/models.json  (providers.<provider>)
                             all        every tool above that is installed
                           Re-running updates the entry in place. Only the bridge entry is
                           touched; the previous file is kept as <file>.bak.apple-intelligence-bridge.
  unregister <target>      Remove only the bridge entry again
  status                   Same as --status

COMMAND FLAGS:
  --port <port>            Port the registered base URL points at (default 11435)
  --provider <id>          Provider id for OpenCode2 and Aside (default apple)
  --model <id>             Model id (default apple-intelligence)
  --set-default            Also make it the tool's default model (OpenCode2, Qwen Code)
  --dry-run                Show what would change, including the entry, without writing
  --config <path>          Edit this file instead of the tool's default config (single target)
  --account <n>            Aside account directory under ~/.aside/u (default 0)

FLAGS:
  --status                 Print macOS version, model availability, languages, capabilities,
                           and whether OpenCode2 / Qwen Code / Aside have the bridge registered
  --diag                   Like --status, plus a one-shot smoke inference with latency
  --prompt <text>          One-shot inference via LanguageModelSession
  --system <text>          System instructions for --prompt
  --port <port>            Start the HTTP bridge (default 11435, loopback only)
  --host <host>            Bind host; only 127.0.0.1 / localhost are accepted
  --compact-system         Truncate system instructions to 1024 chars (logged to stderr)
  --max-context-chars <n>  Drop oldest history / trim system text to fit n chars (logged)
  --serve                  Start the HTTP bridge with defaults
  --version                Print version
  --help                   Show this help

ENDPOINTS:
  GET  /health
  GET  /v1/models
  POST /v1/chat/completions   (stream: false and stream: true SSE)
"""

let opts: CLIOptions
do {
    opts = try parseCLI(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n\n\(usageText)\n".utf8))
    exit(2)
}

switch opts.mode {
case .help:
    print(usageText)
case .version:
    print("apple-intelligence-bridge \(bridgeVersion)")
case .status, .diag:
    let diag = opts.mode == .diag
    let registration = opts.registration
    Task.detached {
        await runDiagnostics(smokeTest: diag, registration: registration)
        exit(0)
    }
    dispatchMain()
case .registration:
    exit(runRegistration(opts.registration))
case .prompt:
    let config = opts.config
    let prompt = opts.promptText ?? ""
    let system = opts.systemText
    Task.detached {
        let runner = ModelRunner(config: config)
        do {
            let result = try await runner.complete(instructions: system, prompt: prompt, temperature: nil, maxTokens: nil)
            print(result.content)
            exit(0)
        } catch {
            let apiError = mapError(error)
            FileHandle.standardError.write(Data("error: \(apiError.message)\n".utf8))
            exit(1)
        }
    }
    dispatchMain()
case .serve:
    do {
        let server = HTTPServer(config: opts.config)
        try server.run()
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(1)
    }
}
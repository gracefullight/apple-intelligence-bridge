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

    var description: String {
        switch self {
        case .unknownFlag(let f): return "unknown flag: \(f)"
        case .missingValue(let f): return "missing value for \(f)"
        case .invalidValue(let f, let v): return "invalid value for \(f): \(v)"
        case .nonLoopbackHost(let h): return "only loopback hosts are allowed (127.0.0.1 or localhost), got: \(h)"
        }
    }
}

struct CLIOptions {
    enum Mode { case help, version, status, diag, prompt, serve }
    var mode: Mode = .help
    var promptText: String?
    var systemText: String?
    var config = BridgeConfig()
}

func parseCLI(_ args: [String]) throws -> CLIOptions {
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

FLAGS:
  --status                 Print macOS version, model availability, languages, capabilities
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
    Task.detached {
        await runDiagnostics(smokeTest: diag)
        exit(0)
    }
    dispatchMain()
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
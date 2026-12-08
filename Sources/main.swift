import Foundation

let opts: CLIOptions
do {
    opts = try parseCLI(Array(CommandLine.arguments.dropFirst()))
} catch {
    printError("\(error)\n\n\(usageText)")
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
    let prompt = opts.promptText ?? ""
    let system = opts.systemText
    Task.detached {
        let runner = ModelRunner()
        do {
            let result = try await runner.complete(instructions: system, prompt: prompt, temperature: nil, maxTokens: nil)
            print(result.content)
            exit(0)
        } catch {
            let apiError = mapError(error)
            printError(apiError.message)
            exit(1)
        }
    }
    dispatchMain()
case .serve:
    if opts.config.maxContextTokens > 0 {
        guard #available(macOS 26.4, *) else {
            printError("--max-context-tokens needs macOS 26.4 or later to count tokens")
            exit(1)
        }
    }
    do {
        let server = HTTPServer(config: opts.config)
        try server.run()
    } catch {
        printError("\(error)")
        exit(1)
    }
}

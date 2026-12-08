import Foundation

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

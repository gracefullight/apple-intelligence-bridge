import Foundation
import FoundationModels

func runDiagnostics(smokeTest: Bool, registration: RegistrationOptions) async {
    let os = ProcessInfo.processInfo.operatingSystemVersionString
    let model = SystemLanguageModel.default
    print("apple-intelligence-bridge \(bridgeVersion)")
    print("macOS: \(os) (\(arch()))")
    print("model: FoundationModels.SystemLanguageModel.default (useCase: general)")

    switch model.availability {
    case .available:
        print("availability: available")
    case .unavailable(let reason):
        print("availability: unavailable (\(unavailableReasonText(reason)))")
    }

    print("contextSize: \(model.contextSize) tokens")
    let languages = Set(model.supportedLanguages
        .map { $0.languageCode?.identifier ?? $0.maximalIdentifier })
        .sorted()
    print("supportedLanguages: \(languages.joined(separator: ", "))")
    let locale = Locale.current
    print("currentLocale: \(locale.identifier) (supported: \(model.supportsLocale(locale)))")

    if #available(macOS 27.0, *) {
        let caps = model.capabilities
        let pairs: [(String, LanguageModelCapabilities.Capability)] = [
            ("toolCalling", .toolCalling),
            ("guidedGeneration", .guidedGeneration),
            ("reasoning", .reasoning),
            ("vision", .vision),
        ]
        let rendered = pairs.map { "\($0.0)=\(caps.contains($0.1))" }.joined(separator: " ")
        print("capabilities: \(rendered)")
    }

    await printIntegrationStatus(registration)

    if smokeTest {
        print("smoke test: sending one-shot prompt...")
        let runner = ModelRunner(config: BridgeConfig())
        let start = Date()
        do {
            let result = try await runner.complete(instructions: nil, prompt: "Reply with exactly: OK", temperature: nil, maxTokens: 16)
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(start))
            print("smoke test response: \(result.content.trimmingCharacters(in: .whitespacesAndNewlines)) (\(elapsed)s)")
            if let usage = result.usage {
                print("smoke test usage: prompt=\(usage.promptTokens) tokens, completion=\(usage.completionTokens) tokens")
            }
        } catch {
            print("smoke test failed: \(mapError(error).message)")
        }
    }
}

private func arch() -> String {
    #if arch(arm64)
    return "arm64"
    #elseif arch(x86_64)
    return "x86_64"
    #else
    return "unknown"
    #endif
}
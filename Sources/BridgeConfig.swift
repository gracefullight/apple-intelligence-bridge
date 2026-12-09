import Foundation

let bridgeVersion = "1.0.0"
let canonicalModelID = "apple-intelligence"
let modelAliases: Set<String> = ["apple-intelligence", "foundation-model", "system-language-model", "default"]

/// The token budget of a bridge started without --max-context-tokens. The
/// model reads its whole prompt before it answers, about 2 s per 1,000
/// tokens, and prompt and answer share its 4,096-token window.
let defaultMaxContextTokens = 2_400

struct BridgeConfig: Sendable {
    var port: UInt16 = 11435
    var host: String = "127.0.0.1"
    var compactSystem = false
    var maxContextChars = 0
    /// 0 sends every request as it came.
    var maxContextTokens = 0
}

func logNotice(_ message: String) {
    FileHandle.standardError.write(Data("[apple-intelligence-bridge] \(message)\n".utf8))
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
}

import Foundation

let bridgeVersion = "1.0.0"
let canonicalModelID = "apple-intelligence"
let modelAliases: Set<String> = ["apple-intelligence", "foundation-model", "system-language-model", "default"]

struct BridgeConfig: Sendable {
    var port: UInt16 = 11435
    var host: String = "127.0.0.1"
    var compactSystem = false
    var maxContextChars = 0
    var maxContextTokens = 0
}

func logNotice(_ message: String) {
    FileHandle.standardError.write(Data("[apple-intelligence-bridge] \(message)\n".utf8))
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
}

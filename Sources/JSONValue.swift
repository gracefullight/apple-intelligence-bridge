import Foundation

/// Order-preserving JSON tree used to edit other tools' config files.
///
/// `JSONSerialization` loses key order and number/escape spelling, which would
/// rewrite a user's whole config for a one-entry change. This tree keeps the
/// original key order plus the raw lexeme of every untouched string and
/// number, so a parse -> serialize round trip of a conventionally formatted
/// file is byte-identical and only the edited entry shows up in a diff.
indirect enum JSONValue {
    case null
    case bool(Bool)
    case number(String)
    case string(String, raw: String?)
    case array([JSONValue])
    case object(JSONObject)

    static func text(_ value: String) -> JSONValue { .string(value, raw: nil) }
    static func int(_ value: Int) -> JSONValue { .number(String(value)) }

    var stringValue: String? {
        if case .string(let s, _) = self { return s }
        return nil
    }

    var objectValue: JSONObject? {
        if case .object(let o) = self { return o }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }
}

struct JSONObject {
    struct Entry {
        var key: String
        var rawKey: String?
        var value: JSONValue
    }

    var entries: [Entry] = []

    init() {}

    init(_ pairs: KeyValuePairs<String, JSONValue>) {
        entries = pairs.map { Entry(key: $0.key, rawKey: nil, value: $0.value) }
    }

    var isEmpty: Bool { entries.isEmpty }
    var keys: [String] { entries.map(\.key) }

    subscript(key: String) -> JSONValue? {
        get { entries.first { $0.key == key }?.value }
        set {
            if let index = entries.firstIndex(where: { $0.key == key }) {
                if let newValue {
                    entries[index].value = newValue
                } else {
                    entries.remove(at: index)
                }
            } else if let newValue {
                entries.append(Entry(key: key, rawKey: nil, value: newValue))
            }
        }
    }
}

struct JSONParseError: Error, CustomStringConvertible {
    let message: String
    let line: Int

    var description: String { "\(message) (line \(line))" }
}

struct JSONParser {
    private let bytes: [UInt8]
    private var pos = 0

    static func parse(_ data: Data) throws -> JSONValue {
        var parser = JSONParser(bytes: [UInt8](data))
        parser.skipByteOrderMark()
        parser.skipWhitespace()
        let value = try parser.parseValue(depth: 0)
        parser.skipWhitespace()
        guard parser.pos == parser.bytes.count else { throw parser.error("unexpected trailing content") }
        return value
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private func error(_ message: String) -> JSONParseError {
        let line = bytes[..<min(pos, bytes.count)].reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
        return JSONParseError(message: message, line: line)
    }

    private mutating func skipByteOrderMark() {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { pos = 3 }
    }

    private mutating func skipWhitespace() {
        while pos < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[pos]) { pos += 1 }
    }

    private mutating func parseValue(depth: Int) throws -> JSONValue {
        guard depth < 512 else { throw error("nesting too deep") }
        guard pos < bytes.count else { throw error("unexpected end of input") }
        switch bytes[pos] {
        case UInt8(ascii: "{"): return try parseObject(depth: depth)
        case UInt8(ascii: "["): return try parseArray(depth: depth)
        case UInt8(ascii: "\""):
            let (value, raw) = try parseString()
            return .string(value, raw: raw)
        case UInt8(ascii: "t"): return try parseLiteral("true", .bool(true))
        case UInt8(ascii: "f"): return try parseLiteral("false", .bool(false))
        case UInt8(ascii: "n"): return try parseLiteral("null", .null)
        case UInt8(ascii: "/"): throw error("comments (JSONC) are not supported")
        default: return try parseNumber()
        }
    }

    private mutating func parseLiteral(_ word: String, _ value: JSONValue) throws -> JSONValue {
        let expected = Array(word.utf8)
        guard pos + expected.count <= bytes.count, Array(bytes[pos..<pos + expected.count]) == expected else {
            throw error("invalid literal")
        }
        pos += expected.count
        return value
    }

    private mutating func parseNumber() throws -> JSONValue {
        let start = pos
        while pos < bytes.count, "+-0123456789.eE".utf8.contains(bytes[pos]) { pos += 1 }
        let raw = String(decoding: bytes[start..<pos], as: UTF8.self)
        guard !raw.isEmpty, Double(raw) != nil else { throw error("invalid value") }
        return .number(raw)
    }

    private mutating func parseString() throws -> (value: String, raw: String) {
        pos += 1
        let start = pos
        var hasEscape = false
        while pos < bytes.count, bytes[pos] != UInt8(ascii: "\"") {
            if bytes[pos] == UInt8(ascii: "\\") {
                hasEscape = true
                pos += 1
            }
            pos += 1
        }
        guard pos < bytes.count else { throw error("unterminated string") }
        let raw = String(decoding: bytes[start..<pos], as: UTF8.self)
        pos += 1
        guard hasEscape else { return (raw, raw) }
        // Escapes are rare in config files; let Foundation decode them.
        guard let decoded = try? JSONSerialization.jsonObject(
            with: Data("\"\(raw)\"".utf8), options: [.fragmentsAllowed]) as? String
        else { throw error("invalid string escape") }
        return (decoded, raw)
    }

    private mutating func parseArray(depth: Int) throws -> JSONValue {
        pos += 1
        var items: [JSONValue] = []
        skipWhitespace()
        if pos < bytes.count, bytes[pos] == UInt8(ascii: "]") {
            pos += 1
            return .array(items)
        }
        while true {
            skipWhitespace()
            items.append(try parseValue(depth: depth + 1))
            skipWhitespace()
            guard pos < bytes.count else { throw error("unterminated array") }
            if bytes[pos] == UInt8(ascii: ",") {
                pos += 1
            } else if bytes[pos] == UInt8(ascii: "]") {
                pos += 1
                return .array(items)
            } else {
                throw error("expected ',' or ']'")
            }
        }
    }

    private mutating func parseObject(depth: Int) throws -> JSONValue {
        pos += 1
        var object = JSONObject()
        skipWhitespace()
        if pos < bytes.count, bytes[pos] == UInt8(ascii: "}") {
            pos += 1
            return .object(object)
        }
        while true {
            skipWhitespace()
            guard pos < bytes.count else { throw error("unterminated object") }
            if bytes[pos] == UInt8(ascii: "/") { throw error("comments (JSONC) are not supported") }
            guard bytes[pos] == UInt8(ascii: "\"") else { throw error("expected a string key") }
            let (key, rawKey) = try parseString()
            skipWhitespace()
            guard pos < bytes.count, bytes[pos] == UInt8(ascii: ":") else { throw error("expected ':'") }
            pos += 1
            skipWhitespace()
            let value = try parseValue(depth: depth + 1)
            object.entries.append(JSONObject.Entry(key: key, rawKey: rawKey, value: value))
            skipWhitespace()
            guard pos < bytes.count else { throw error("unterminated object") }
            if bytes[pos] == UInt8(ascii: ",") {
                pos += 1
            } else if bytes[pos] == UInt8(ascii: "}") {
                pos += 1
                return .object(object)
            } else {
                throw error("expected ',' or '}'")
            }
        }
    }
}

/// Serializes in the `JSON.stringify(value, null, indent)` layout that
/// OpenCode, Qwen Code and Aside all use for their config files.
struct JSONWriter {
    var indent = "  "

    func serialize(_ value: JSONValue, trailingNewline: Bool = true) -> String {
        var out = ""
        write(value, level: 0, into: &out)
        if trailingNewline { out += "\n" }
        return out
    }

    private func write(_ value: JSONValue, level: Int, into out: inout String) {
        switch value {
        case .null: out += "null"
        case .bool(let flag): out += flag ? "true" : "false"
        case .number(let raw): out += raw
        case .string(let text, let raw): out += "\"\(raw ?? Self.escape(text))\""
        case .array(let items):
            guard !items.isEmpty else {
                out += "[]"
                return
            }
            let pad = String(repeating: indent, count: level + 1)
            out += "[\n"
            for (index, item) in items.enumerated() {
                out += pad
                write(item, level: level + 1, into: &out)
                out += index == items.count - 1 ? "\n" : ",\n"
            }
            out += String(repeating: indent, count: level) + "]"
        case .object(let object):
            guard !object.isEmpty else {
                out += "{}"
                return
            }
            let pad = String(repeating: indent, count: level + 1)
            out += "{\n"
            for (index, entry) in object.entries.enumerated() {
                out += "\(pad)\"\(entry.rawKey ?? Self.escape(entry.key))\": "
                write(entry.value, level: level + 1, into: &out)
                out += index == object.entries.count - 1 ? "\n" : ",\n"
            }
            out += String(repeating: indent, count: level) + "}"
        }
    }

    static func escape(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    /// Indent unit of an existing document: the leading whitespace of its
    /// first indented line, falling back to two spaces.
    static func detectIndent(in text: String) -> String {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).dropFirst() {
            let lead = line.prefix { $0 == " " || $0 == "\t" }
            if !lead.isEmpty { return String(lead) }
        }
        return "  "
    }
}

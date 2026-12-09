import Foundation
import FoundationModels

enum SocketError: Error, CustomStringConvertible {
    case createFailed
    case bindFailed(UInt16, Int32)
    case listenFailed
    case readFailed
    case writeFailed
    case requestTooLarge
    case malformedRequest

    var description: String {
        switch self {
        case .createFailed: return "failed to create socket"
        case .bindFailed(let port, let err): return "failed to bind 127.0.0.1:\(port) (errno \(err)); is another bridge already running?"
        case .listenFailed: return "listen() failed"
        case .readFailed: return "socket read failed"
        case .writeFailed: return "socket write failed (client disconnected?)"
        case .requestTooLarge: return "request exceeds size limit"
        case .malformedRequest: return "malformed HTTP request"
        }
    }
}

func sendAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
        guard let base = buf.baseAddress else { return }
        var offset = 0
        while offset < buf.count {
            let n = send(fd, base.advanced(by: offset), buf.count - offset, 0)
            if n < 0 {
                if errno == EINTR { continue }
                throw SocketError.writeFailed
            }
            if n == 0 { throw SocketError.writeFailed }
            offset += n
        }
    }
}

func sendJSONResponse(_ fd: Int32, status: Int, object: Any, extraHeaders: String = "") throws {
    let body = try JSONSerialization.data(withJSONObject: object)
    let reasons: [Int: String] = [200: "OK", 204: "No Content", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large", 422: "Unprocessable Entity", 429: "Too Many Requests", 500: "Internal Server Error", 503: "Service Unavailable"]
    let header = "HTTP/1.1 \(status) \(reasons[status] ?? "OK")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n\(extraHeaders)\r\n"
    try sendAll(fd, Data(header.utf8))
    try sendAll(fd, body)
}

func sendSSEHeaders(_ fd: Int32, extraHeaders: String = "") throws {
    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n\(extraHeaders)\r\n"
    try sendAll(fd, Data(header.utf8))
}

func sendSSEEvent(_ fd: Int32, object: Any) throws {
    let json = try JSONSerialization.data(withJSONObject: object)
    var event = Data("data: ".utf8)
    event.append(json)
    event.append(Data("\n\n".utf8))
    try sendAll(fd, event)
}

struct HTTPRequest {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data
}

func readRequest(_ fd: Int32) throws -> HTTPRequest {
    var buffer = Data()
    let headerLimit = 64 * 1024
    let bodyLimit = 32 * 1024 * 1024
    var chunk = [UInt8](repeating: 0, count: 16384)
    var headerEnd: Range<Data.Index>?
    while headerEnd == nil {
        let n = recv(fd, &chunk, chunk.count, 0)
        if n < 0 {
            if errno == EINTR { continue }
            throw SocketError.readFailed
        }
        if n == 0 { throw SocketError.malformedRequest }
        buffer.append(contentsOf: chunk[0..<n])
        headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
        if buffer.count > headerLimit && headerEnd == nil { throw SocketError.requestTooLarge }
    }
    guard let end = headerEnd else { throw SocketError.malformedRequest }
    let headerData = buffer[..<end.lowerBound]
    guard let headerText = String(data: headerData, encoding: .utf8) else { throw SocketError.malformedRequest }
    var lines = headerText.components(separatedBy: "\r\n")
    let requestLine = lines.removeFirst().split(separator: " ")
    guard requestLine.count >= 2 else { throw SocketError.malformedRequest }
    let method = String(requestLine[0])
    let path = String(requestLine[1]).split(separator: "?").first.map(String.init) ?? "/"
    var headers: [String: String] = [:]
    for line in lines {
        if let colon = line.firstIndex(of: ":") {
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
    }
    var body = Data(buffer[end.upperBound...])
    let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
    if contentLength > bodyLimit { throw SocketError.requestTooLarge }
    if headers["expect"]?.lowercased() == "100-continue" {
        try sendAll(fd, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
    }
    while body.count < contentLength {
        let n = recv(fd, &chunk, min(chunk.count, contentLength - body.count), 0)
        if n < 0 {
            if errno == EINTR { continue }
            throw SocketError.readFailed
        }
        if n == 0 { throw SocketError.malformedRequest }
        body.append(contentsOf: chunk[0..<n])
    }
    return HTTPRequest(method: method, path: path, headers: headers, body: body)
}

final class HTTPServer {
    private let config: BridgeConfig
    private let runner = ModelRunner()

    init(config: BridgeConfig) {
        self.config = config
    }

    func run() throws {
        signal(SIGPIPE, SIG_IGN)
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw SocketError.createFailed }
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = config.port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw SocketError.bindFailed(config.port, errno) }
        guard listen(listenFD, 16) == 0 else { throw SocketError.listenFailed }

        logNotice("listening on http://127.0.0.1:\(config.port)/v1 (model: \(canonicalModelID))")
        if config.compactSystem { logNotice("--compact-system enabled: system instructions capped at 1024 chars") }
        if config.maxContextChars > 0 { logNotice("--max-context-chars \(config.maxContextChars) enabled") }
        if #available(macOS 26.4, *), config.maxContextTokens > 0 {
            logNotice("--max-context-tokens \(config.maxContextTokens) enabled")
            // The first count in a process takes over a second; pay it now.
            Task.detached { _ = try? await SystemLanguageModel.default.tokenCount(for: "warm-up") }
        }

        let config = self.config
        let runner = self.runner
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                throw SocketError.listenFailed
            }
            DispatchQueue.global().async {
                handleConnection(fd, config: config, runner: runner)
            }
        }
    }
}

private func handleConnection(_ fd: Int32, config: BridgeConfig, runner: ModelRunner) {
    var timeout = timeval(tv_sec: 60, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    defer { close(fd) }
    do {
        let request = try readRequest(fd)
        switch (request.method, request.path) {
        case ("GET", "/health"):
            switch SystemLanguageModel.default.availability {
            case .available:
                try sendJSONResponse(fd, status: 200, object: ["status": "ok", "availability": "available"])
            case .unavailable(let reason):
                try sendJSONResponse(fd, status: 503, object: ["status": "unavailable", "availability": "unavailable", "reason": unavailableReasonText(reason)])
            }
        case ("GET", "/v1/models"):
            try sendJSONResponse(fd, status: 200, object: modelsJSON())
        case ("POST", "/v1/chat/completions"):
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached {
                await handleChat(fd: fd, body: request.body, config: config, runner: runner)
                semaphore.signal()
            }
            semaphore.wait()
        case ("OPTIONS", _):
            let header = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\nConnection: close\r\n\r\n"
            try sendAll(fd, Data(header.utf8))
        default:
            try sendJSONResponse(fd, status: 404, object: errorJSON(APIError(status: 404, type: "invalid_request_error", code: "not_found", message: "Unknown route \(request.method) \(request.path). Available: GET /health, GET /v1/models, POST /v1/chat/completions.")))
        }
    } catch SocketError.malformedRequest {
        // Client closed before sending a full request; nothing to answer.
    } catch {
        try? sendJSONResponse(fd, status: 400, object: errorJSON(APIError(status: 400, type: "invalid_request_error", code: "bad_request", message: String(describing: error))))
    }
}

private func handleChat(fd: Int32, body: Data, config: BridgeConfig, runner: ModelRunner) async {
    let id = "chatcmpl-" + UUID().uuidString.lowercased()
    let created = Int(Date().timeIntervalSince1970)
    var streamStarted = false
    do {
        let request = try await parseChatRequest(body, config: config)
        let responseModel = request.model
        let selectionHeader = request.selection.map { "X-Context-Selection: \($0.headerValue)\r\n" } ?? ""
        if request.stream {
            try sendSSEHeaders(fd, extraHeaders: selectionHeader)
            streamStarted = true
            try sendSSEEvent(fd, object: chunkJSON(id: id, created: created, model: responseModel, delta: ["role": "assistant"], finishReason: nil))
            let usage = try await runner.stream(
                instructions: request.instructions,
                prompt: request.prompt,
                temperature: request.temperature,
                maxTokens: request.maxTokens
            ) { delta in
                (try? sendSSEEvent(fd, object: chunkJSON(id: id, created: created, model: responseModel, delta: ["content": delta], finishReason: nil))) != nil
            }
            try sendSSEEvent(fd, object: chunkJSON(id: id, created: created, model: responseModel, delta: [:], finishReason: "stop", usage: usage))
            try sendAll(fd, Data("data: [DONE]\n\n".utf8))
        } else {
            let result = try await runner.complete(
                instructions: request.instructions,
                prompt: request.prompt,
                temperature: request.temperature,
                maxTokens: request.maxTokens
            )
            try sendJSONResponse(fd, status: 200, object: completionJSON(id: id, created: created, model: responseModel, content: result.content, usage: result.usage), extraHeaders: selectionHeader)
        }
    } catch {
        let apiError = mapError(error, tokenBudget: config.maxContextTokens)
        logNotice("chat request failed: [\(apiError.code)] \(apiError.message)")
        if streamStarted {
            try? sendSSEEvent(fd, object: errorJSON(apiError))
            try? sendAll(fd, Data("data: [DONE]\n\n".utf8))
        } else {
            try? sendJSONResponse(fd, status: apiError.status, object: errorJSON(apiError))
        }
    }
}
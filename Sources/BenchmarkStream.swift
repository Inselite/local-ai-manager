import Foundation

/// Fixtures feed the same incremental parser as the real, bounded HTTP stream.
protocol BenchmarkStreamTransport: Sendable {
    func stream(_ request: URLRequest, maximumResponseBytes: Int,
                receive: @escaping @Sendable (BenchmarkStreamEvent) async throws -> Void) async throws
}

enum BenchmarkStreamEvent: Sendable {
    case response(HTTPURLResponse)
    case bytes(Data)
}

private struct BenchmarkURLStream: BenchmarkStreamTransport {
    func stream(_ request: URLRequest, maximumResponseBytes: Int,
                receive: @escaping @Sendable (BenchmarkStreamEvent) async throws -> Void) async throws {
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = 300
        let session = URLSession(configuration: configuration, delegate: RuntimeHTTPPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw streamFailure("Invalid benchmark HTTP response.") }
            guard response.expectedContentLength <= Int64(maximumResponseBytes) else {
                throw streamFailure("Benchmark response exceeds the byte limit.")
            }
            try await receive(.response(http))
            var count = 0
            var chunk = Data()
            chunk.reserveCapacity(16_384)
            for try await byte in bytes {
                try Task.checkCancellation()
                guard count < maximumResponseBytes else { throw streamFailure("Benchmark response exceeds the byte limit.") }
                count += 1
                chunk.append(byte)
                // Deliver complete lines immediately, rather than delaying TTFT for a full buffer.
                if byte == 10 || chunk.count == 16_384 {
                    try await receive(.bytes(chunk))
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if !chunk.isEmpty { try await receive(.bytes(chunk)) }
            try Task.checkCancellation()
        } onCancel: {
            // Interrupt an idle socket too, not just the next iteration of AsyncBytes.
            session.invalidateAndCancel()
        }
    }
}

private struct BenchmarkServerError: Decodable {
    init(from decoder: Decoder) throws {}
}

private protocol BenchmarkChunk: Decodable {
    var error: BenchmarkServerError? { get }
}

private func streamFailure(_ message: String) -> RuntimeError { RuntimeError(message) }

struct BenchmarkStream: Sendable {
    private let transport: any BenchmarkStreamTransport
    private let now: @Sendable () -> UInt64
    static let maximumResponseBytes = 8 * 1024 * 1024

    init() {
        transport = BenchmarkURLStream()
        now = { DispatchTime.now().uptimeNanoseconds }
    }

    init(transport: any BenchmarkStreamTransport,
         now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.transport = transport
        self.now = now
    }

    func generate(_ request: BenchmarkRequest) async throws -> BenchmarkReply {
        try Task.checkCancellation()
        let native = request.engine == .ollama
        guard native || [.llamaCPP, .mlx, .splash, .ds4].contains(request.engine) ||
                (request.engine == .rapidMLX && request.chatEffort != nil) else {
            throw streamFailure("This engine does not support plain-prompt benchmarks.")
        }
        guard (1...65535).contains(request.port), (1...1_048_576).contains(request.context),
              (1...65_536).contains(request.maxTokens), request.maxTokens <= request.context,
              !request.model.isEmpty, request.model.utf8.count <= 4096,
              !request.model.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !request.prompt.isEmpty, request.prompt.utf8.count <= 512 * 1024 else {
            throw streamFailure("Invalid benchmark request bounds.")
        }
        let chat = request.chatEffort != nil
        guard !chat || [.splash, .rapidMLX].contains(request.engine) else { throw streamFailure("Unsupported chat endpoint.") }
        let path = native ? "/api/generate" : (chat ? "/v1/chat/completions" : "/v1/completions")
        let url = URL(string: "http://127.0.0.1:\(request.port)\(path)")!
        var http = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        http.httpMethod = "POST"
        http.httpShouldHandleCookies = false
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.setValue(native ? "application/x-ndjson" : "text/event-stream", forHTTPHeaderField: "Accept")
        var body: [String: Any]
        if native {
            body = ["model": request.model, "prompt": request.prompt, "raw": true, "stream": true,
                    "keep_alive": "5m", "options": ["num_ctx": request.context, "num_predict": request.maxTokens,
                                                   "temperature": 0, "seed": 0]]
        } else {
            body = ["model": request.model, "temperature": 0,
                    "max_tokens": request.maxTokens, "stream": true,
                    "stream_options": ["include_usage": true]]
            if let effort = request.chatEffort {
                body["messages"] = [["role": "user", "content": request.prompt]]
                body["reasoning_effort"] = effort == .off ? "none" : effort.rawValue
                body["chat_template_kwargs"] = ["enable_thinking": effort != .off]
            } else { body["prompt"] = request.prompt }
        }
        if let salt = request.cacheSalt {
            guard request.engine == .splash, !salt.isEmpty else { throw streamFailure("Unsupported cache isolation setting.") }
            body["cache_salt"] = salt
        }
        http.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let parser = BenchmarkStreamParser(native: native, chat: chat, url: url, start: now(), now: now)
        do {
            try await transport.stream(http, maximumResponseBytes: Self.maximumResponseBytes) { event in
                try Task.checkCancellation()
                try await parser.receive(event)
            }
            try Task.checkCancellation()
            return try await parser.finish()
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let safe = error as? RuntimeError { throw safe }
            // URLSession and decoders can include URLs, server bodies or model paths.
            throw streamFailure("Benchmark stream failed or disconnected.")
        }
    }
}
private actor BenchmarkStreamParser {
    private struct Native: BenchmarkChunk {
        let error: BenchmarkServerError?
        let response: String
        let done: Bool
        let done_reason: String?
        let prompt_eval_count: Int?
        let eval_count: Int?
        let load_duration: Double?
        let prompt_eval_duration: Double?
        let eval_duration: Double?
    }
    private struct Completion: BenchmarkChunk {
        let error: BenchmarkServerError?
        struct Choice: Decodable {
            let index: Int
            let text: String?
            let finish_reason: String?
            struct Delta: Decodable {
                let content: String?
                let reasoning_content: String?
                let reasoning: String?
            }
            let delta: Delta?
        }
        struct Usage: Decodable {
            let prompt_tokens: Int?
            let completion_tokens: Int?
            struct PromptDetails: Decodable { let cached_tokens: Int? }
            let prompt_tokens_details: PromptDetails?
        }
        struct Timings: Decodable {
            let predicted_n: Int?
            let prompt_ms: Double?
            let predicted_ms: Double?
        }
        let choices: [Choice]
        let usage: Usage?
        let timings: Timings?
    }

    private let native: Bool
    private let chat: Bool
    private let url: URL
    private let start: UInt64
    private let now: @Sendable () -> UInt64
    private var receivedResponse = false
    private var byteCount = 0
    private var line = Data()
    private var eventData = ""
    private var hasEventData = false
    private var text = ""
    private var firstMS: Double?
    private var reason: String?
    private var terminal = false
    private var promptTokens: Int?
    private var cachedPromptTokens: Int?
    private var generatedTokens: Int?
    private var loadMS: Double?
    private var prefillMS: Double?
    private var decodeMS: Double?
    private let maximumRecordBytes = 1024 * 1024

    init(native: Bool, chat: Bool, url: URL, start: UInt64, now: @escaping @Sendable () -> UInt64) {
        self.chat = chat
        self.native = native
        self.url = url
        self.start = start
        self.now = now
    }

    func receive(_ event: BenchmarkStreamEvent) throws {
        switch event {
        case .response(let response):
            guard !receivedResponse, response.url == url, response.statusCode == 200,
                  response.expectedContentLength <= Int64(BenchmarkStream.maximumResponseBytes) else {
                throw streamFailure("Benchmark HTTP response was rejected (status \(response.statusCode)).")
            }
            let mime = response.mimeType?.lowercased()
            guard native ? ["application/x-ndjson", "application/json", "application/ndjson"].contains(mime ?? "") : mime == "text/event-stream" else {
                throw streamFailure("Unexpected benchmark stream content type.")
            }
            receivedResponse = true
        case .bytes(let data):
            guard receivedResponse, data.count <= BenchmarkStream.maximumResponseBytes - byteCount else {
                throw streamFailure("Benchmark response exceeds the byte limit or lacks HTTP headers.")
            }
            byteCount += data.count
            var beginning = data.startIndex
            for index in data.indices where data[index] == 10 {
                try appendLine(data[beginning..<index])
                try consumeLine()
                beginning = data.index(after: index)
            }
            try appendLine(data[beginning..<data.endIndex])
        }
    }

    private func appendLine(_ bytes: Data.SubSequence) throws {
        guard bytes.count <= maximumRecordBytes - line.count else { throw streamFailure("Benchmark stream record is too large.") }
        line.append(contentsOf: bytes)
    }

    private func consumeLine() throws {
        if line.last == 13 { line.removeLast() }
        guard let value = String(data: line, encoding: .utf8) else { throw streamFailure("Invalid benchmark stream encoding.") }
        line.removeAll(keepingCapacity: true)
        if native {
            if !value.isEmpty { try consumeNative(value) }
            return
        }
        if value.isEmpty {
            if hasEventData {
                try consumeCompletion(eventData)
                eventData.removeAll(keepingCapacity: true)
                hasEventData = false
            }
            return
        }
        if value.hasPrefix(":") { return }
        let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let field = String(parts[0])
        var payload = parts.count == 2 ? String(parts[1]) : ""
        if payload.first == " " { payload.removeFirst() }
        switch field {
        case "data":
            let size = eventData.utf8.count + payload.utf8.count + (hasEventData ? 1 : 0)
            guard size <= maximumRecordBytes else { throw streamFailure("Benchmark stream event is too large.") }
            if hasEventData { eventData.append("\n") }
            eventData.append(payload)
            hasEventData = true
        case "event":
            guard payload != "error" else { throw streamFailure("The benchmark server reported an error.") }
        case "id", "retry": break
        default: throw streamFailure("Malformed benchmark SSE framing.")
        }
    }

    private func decode<T: BenchmarkChunk>(_ type: T.Type, _ value: String) throws -> T {
        guard let result = try? JSONDecoder().decode(type, from: Data(value.utf8)), result.error == nil else {
            throw streamFailure("Malformed benchmark stream data or server error.")
        }
        return result
    }

    private func appendText(_ value: String) {
        guard !value.isEmpty else { return }
        if firstMS == nil { firstMS = milliseconds() }
        text.append(value)
    }

    private func milliseconds() -> Double {
        let end = now()
        return Double(end >= start ? end - start : 0) / 1_000_000
    }

    private func count(_ value: Int?, existing: Int?) throws -> Int? {
        guard let value else { return existing }
        guard value >= 0, existing == nil || existing == value else { throw streamFailure("Invalid or conflicting benchmark token counts.") }
        return value
    }

    private func timing(_ value: Double?, existing: Double?, divisor: Double = 1) throws -> Double? {
        guard let value else { return existing }
        guard value.isFinite, value >= 0 else { throw streamFailure("Invalid benchmark server timing.") }
        let result = value / divisor
        guard existing == nil || existing == result else { throw streamFailure("Conflicting benchmark server timings.") }
        return result
    }

    private func consumeNative(_ value: String) throws {
        guard !terminal else { throw streamFailure("Unexpected data after benchmark completion.") }
        let chunk = try decode(Native.self, value)
        appendText(chunk.response)
        if chunk.done {
            let finish = chunk.done_reason ?? "done"
            guard ["done", "stop", "length"].contains(finish) else { throw streamFailure("Benchmark generation did not finish normally.") }
            promptTokens = try count(chunk.prompt_eval_count, existing: promptTokens)
            generatedTokens = try count(chunk.eval_count, existing: generatedTokens)
            loadMS = try timing(chunk.load_duration, existing: loadMS, divisor: 1_000_000)
            prefillMS = try timing(chunk.prompt_eval_duration, existing: prefillMS, divisor: 1_000_000)
            decodeMS = try timing(chunk.eval_duration, existing: decodeMS, divisor: 1_000_000)
            reason = finish
            terminal = true
        }
    }

    private func consumeCompletion(_ value: String) throws {
        guard !terminal else { throw streamFailure("Unexpected data after benchmark completion.") }
        if value == "[DONE]" {
            guard reason != nil else { throw streamFailure("Benchmark stream lacks a finish reason.") }
            terminal = true
            return
        }
        let chunk = try decode(Completion.self, value)
        guard chunk.choices.count <= 1, !chunk.choices.isEmpty || chunk.usage != nil || chunk.timings != nil else {
            throw streamFailure("Benchmark stream lacks completion data.")
        }
        if let choice = chunk.choices.first {
            let hasPayload = chat ? choice.delta != nil : choice.text != nil
            guard reason == nil, choice.index == 0, hasPayload || choice.finish_reason != nil else {
                throw streamFailure("Invalid benchmark completion choice.")
            }
            if chat {
                if firstMS == nil, let delta = choice.delta,
                   delta.reasoning_content?.isEmpty == false || delta.reasoning?.isEmpty == false { firstMS = milliseconds() }
                appendText(choice.delta?.content ?? "")
            } else { appendText(choice.text ?? "") }
            if let finish = choice.finish_reason {
                guard ["stop", "length"].contains(finish) else { throw streamFailure("Benchmark generation did not finish normally.") }
                reason = finish
            }
        }
        if let usage = chunk.usage {
            guard usage.prompt_tokens != nil || usage.completion_tokens != nil else { throw streamFailure("Invalid benchmark token usage.") }
            promptTokens = try count(usage.prompt_tokens, existing: promptTokens)
            cachedPromptTokens = try count(usage.prompt_tokens_details?.cached_tokens, existing: cachedPromptTokens)
            generatedTokens = try count(usage.completion_tokens, existing: generatedTokens)
        }
        if let timings = chunk.timings {
            // llama.cpp prompt_n counts uncached prefill, not the full prompt.
            // Only usage.prompt_tokens authoritatively reports the latter.
            generatedTokens = try count(timings.predicted_n, existing: generatedTokens)
            prefillMS = try timing(timings.prompt_ms, existing: prefillMS)
            decodeMS = try timing(timings.predicted_ms, existing: decodeMS)
        }
    }

    func finish() throws -> BenchmarkReply {
        if native && !line.isEmpty { try consumeLine() }
        guard receivedResponse, terminal, let firstMS, let reason, chat || !text.isEmpty,
              line.isEmpty, !hasEventData else { throw streamFailure("Benchmark stream was truncated or contained no generated text.") }
        return BenchmarkReply(text: text, promptTokens: promptTokens, generatedTokens: generatedTokens,
                              firstTokenMS: firstMS, elapsedMS: milliseconds(), finishReason: reason,
                              serverLoadMS: loadMS, serverPrefillMS: prefillMS, serverDecodeMS: decodeMS,
                              cachedPromptTokens: cachedPromptTokens, finalChannelOnly: chat)
    }
}
